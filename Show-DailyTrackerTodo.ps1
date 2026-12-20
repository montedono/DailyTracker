<#
.SYNOPSIS
    Offline HTML TO DO & Dashboard viewer for DailyTracker SavedVariables.
.DESCRIPTION
    Reads DailyTracker.lua (strictly read-only), evaluates all characters and accounts
    against the current live clock (server resets, overnight trait research completions,
    mail expiry timers, seasonal event windows, and overrides), and writes a self-contained
    offline dark-theme HTML dashboard featuring an "All Accounts TO DO" overview plus
    per-account Primary, Alternate, and Vanity tabs.
#>
[CmdletBinding()]
param(
    [string]$SavedVarsPath = (Join-Path $env:USERPROFILE 'Documents\Elder Scrolls Online\live\SavedVariables\DailyTracker.lua'),
    [string]$OutHtml = (Join-Path $env:USERPROFILE 'OneDrive\Documents\AddonsByMonte\DailyTracker_Todo.html'),
    [switch]$NoOpen
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $SavedVarsPath -PathType Leaf)) {
    throw "DailyTracker SavedVariables file not found: $SavedVarsPath"
}

$svInfo = Get-Item -LiteralPath $SavedVarsPath
$svText = [System.IO.File]::ReadAllText($SavedVarsPath, [System.Text.Encoding]::UTF8)

# ------------------------------------------------------------------------------
# Fast Recursive-Descent Lua Table Parser (Zero External Modules, Case-Sensitive)
# ------------------------------------------------------------------------------

$script:LuaTokRegex = [regex]::new(
    '(?s)--[^\n]*|"(?:\\.|[^"\\])*"|\{|\}|\[|\]|=|,|;|(?<![A-Za-z0-9_])(?:true|false|nil)(?![A-Za-z0-9_])|-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?|[A-Za-z_][A-Za-z0-9_]*',
    [System.Text.RegularExpressions.RegexOptions]::Compiled
)

function Unescape-LuaString {
    param([string]$Quoted)
    $inner = $Quoted.Substring(1, $Quoted.Length - 2)
    if ($inner.IndexOf('\') -lt 0) { return $inner }
    $sb = New-Object System.Text.StringBuilder($inner.Length)
    $len = $inner.Length
    $i = 0
    while ($i -lt $len) {
        $ch = $inner[$i]
        if ($ch -eq '\' -and ($i + 1) -lt $len) {
            $next = $inner[$i + 1]
            switch ($next) {
                'n' { [void]$sb.Append("`n"); $i += 2 }
                'r' { [void]$sb.Append("`r"); $i += 2 }
                't' { [void]$sb.Append("`t"); $i += 2 }
                '"' { [void]$sb.Append('"');  $i += 2 }
                "'" { [void]$sb.Append("'");  $i += 2 }
                '\' { [void]$sb.Append('\');  $i += 2 }
                default {
                    if ($next -ge '0' -and $next -le '9') {
                        $j = $i + 1
                        $code = 0
                        $digits = 0
                        while ($j -lt $len -and $digits -lt 3 -and $inner[$j] -ge '0' -and $inner[$j] -le '9') {
                            $code = ($code * 10) + ([int]$inner[$j] - [int][char]'0')
                            $j++
                            $digits++
                        }
                        [void]$sb.Append([char]$code)
                        $i = $j
                    } else {
                        [void]$sb.Append($next)
                        $i += 2
                    }
                }
            }
        } else {
            [void]$sb.Append($ch)
            $i++
        }
    }
    return $sb.ToString()
}

function Parse-LuaSavedVariables {
    param([string]$Text, [string]$RootVarName = 'DailyTrackerData')

    $matches = $script:LuaTokRegex.Matches($Text)
    $toks = New-Object System.Collections.Generic.List[string]($matches.Count)
    foreach ($m in $matches) {
        $v = $m.Value
        if (-not $v.StartsWith('--')) {
            [void]$toks.Add($v)
        }
    }

    $count = $toks.Count
    $pos = 0
    while ($pos -lt ($count - 2)) {
        if ($toks[$pos] -ceq $RootVarName -and $toks[$pos + 1] -eq '=') {
            $pos += 2
            break
        }
        $pos++
    }
    if ($pos -ge $count -or $toks[$pos] -ne '{') {
        throw "Could not locate '$RootVarName = { ... }' in SavedVariables."
    }

    # Iterative stack-based parser (avoids PowerShell call-stack depth overhead & runs very fast)
    $root = New-Object System.Collections.Hashtable
    $tableStack = New-Object System.Collections.Generic.Stack[object]
    $seqStack = New-Object System.Collections.Generic.Stack[int]
    $tableStack.Push($root)
    $seqStack.Push(1)
    $pos++ # consume opening '{'

    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $numStyle = [System.Globalization.NumberStyles]::Float

    while ($pos -lt $count -and $tableStack.Count -gt 0) {
        $t = $toks[$pos]
        if ($t -eq '}') {
            [void]$tableStack.Pop()
            [void]$seqStack.Pop()
            $pos++
            if ($pos -lt $count -and ($toks[$pos] -eq ',' -or $toks[$pos] -eq ';')) {
                $pos++
            }
            continue
        }
        if ($t -eq ',' -or $t -eq ';') {
            $pos++
            continue
        }

        $curTable = $tableStack.Peek()
        $hasKey = $false
        $key = $null

        if ($t -eq '[') {
            $pos++
            if ($pos -ge $count) { throw 'Unexpected EOF inside Lua table key.' }
            $kt = $toks[$pos]
            if ($kt.StartsWith('"')) {
                $key = Unescape-LuaString $kt
            } else {
                $longKey = [long]0
                if ([long]::TryParse($kt, [System.Globalization.NumberStyles]::Integer, $inv, [ref]$longKey)) {
                    $key = $longKey
                } else {
                    $dblKey = [double]0
                    if ([double]::TryParse($kt, $numStyle, $inv, [ref]$dblKey)) {
                        $key = $dblKey
                    } else {
                        $key = $kt
                    }
                }
            }
            $pos++
            if ($pos -ge $count -or $toks[$pos] -ne ']') { throw "Expected ']' after Lua key at token $pos." }
            $pos++
            if ($pos -ge $count -or $toks[$pos] -ne '=') { throw "Expected '=' after Lua key at token $pos." }
            $pos++
            $hasKey = $true
        } elseif (($pos + 1) -lt $count -and $toks[$pos + 1] -eq '=') {
            $key = $t
            $pos += 2
            $hasKey = $true
        } else {
            $seqIdx = $seqStack.Pop()
            $key = [long]$seqIdx
            $seqStack.Push($seqIdx + 1)
            $hasKey = $true
        }

        if ($pos -ge $count) { throw 'Unexpected EOF expecting Lua value.' }
        $vt = $toks[$pos]
        if ($vt -eq '{') {
            $child = New-Object System.Collections.Hashtable
            $curTable[$key] = $child
            $tableStack.Push($child)
            $seqStack.Push(1)
            $pos++
        } else {
            $val = $null
            if ($vt.StartsWith('"')) {
                $val = Unescape-LuaString $vt
            } elseif ($vt -ceq 'true') {
                $val = $true
            } elseif ($vt -ceq 'false') {
                $val = $false
            } elseif ($vt -ceq 'nil') {
                $val = $null
            } else {
                $longVal = [long]0
                if ([long]::TryParse($vt, [System.Globalization.NumberStyles]::Integer, $inv, [ref]$longVal)) {
                    $val = $longVal
                } else {
                    $dblVal = [double]0
                    if ([double]::TryParse($vt, $numStyle, $inv, [ref]$dblVal)) {
                        $val = $dblVal
                    } else {
                        $val = $vt
                    }
                }
            }
            if ($null -ne $val) {
                $curTable[$key] = $val
            }
            $pos++
            if ($pos -lt $count -and ($toks[$pos] -eq ',' -or $toks[$pos] -eq ';')) {
                $pos++
            }
        }
    }

    return $root
}

# ------------------------------------------------------------------------------
# Safe Table Access, Time/Reset Helpers & Constants
# ------------------------------------------------------------------------------

function Is-Table {
    param($Obj)
    return ($null -ne $Obj -and $Obj -is [System.Collections.IDictionary])
}

function Get-Val {
    param($Table, $Key, $Default = $null)
    if ($null -eq $Table -or -not ($Table -is [System.Collections.IDictionary])) { return $Default }
    if ($Table.Contains($Key)) { return $Table[$Key] }
    return $Default
}

function Get-Num {
    param($Table, $Key, [double]$Default = 0)
    $v = Get-Val $Table $Key $null
    if ($null -eq $v) { return $Default }
    if ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal]) {
        $d = [double]$v
        if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $Default }
        return $d
    }
    return $Default
}

function Get-NullableNum {
    param($Table, $Key)
    $v = Get-Val $Table $Key $null
    if ($null -eq $v) { return $null }
    if ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal]) {
        $d = [double]$v
        if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $null }
        return $d
    }
    return $null
}

function Get-Bool {
    param($Table, $Key, [bool]$Default = $false)
    $v = Get-Val $Table $Key $null
    if ($v -is [bool]) { return $v }
    return $Default
}

function Get-Str {
    param($Table, $Key, [string]$Default = '')
    $v = Get-Val $Table $Key $null
    if ($v -is [string] -and $v -ne '') { return $v }
    return $Default
}

function Get-SeqList {
    param($Table)
    $list = New-Object System.Collections.Generic.List[object]
    if (-not (Is-Table $Table)) { return ,$list }
    $i = [long]1
    while ($Table.Contains($i)) {
        [void]$list.Add($Table[$i])
        $i++
    }
    return ,$list
}

function Normalize-AccountName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return '' }
    $t = $Name.Trim().ToLowerInvariant()
    if ($t -eq '' -or $t -eq '@') { return '' }
    if (-not $t.StartsWith('@')) { return '@' + $t }
    return $t
}

function Normalize-ServerName {
    param([string]$Server)
    if ([string]::IsNullOrWhiteSpace($Server)) { return '' }
    $l = $Server.Trim().ToLowerInvariant()
    if ($l -eq 'pts' -or $l.Contains('pts')) { return 'PTS' }
    if ($l -eq 'eu' -or $l.StartsWith('eu ') -or $l.EndsWith('-eu') -or $l.Contains('eu megaserver')) { return 'EU' }
    if ($l -eq 'na' -or $l.StartsWith('na ') -or $l.Contains('na megaserver') -or $l.StartsWith('xb1live') -or $l.StartsWith('ps4live') -or $l.StartsWith('ps5live') -or $l.EndsWith('live')) { return 'NA' }
    return $Server.Trim().ToUpperInvariant()
}

$script:UnixEpochUtc = [DateTime]::SpecifyKind([DateTime]'1970-01-01T00:00:00', [DateTimeKind]::Utc)
$script:NowUtc = [DateTime]::UtcNow
$script:NowLocal = [DateTime]::Now
$script:NowTs = [long][Math]::Floor(($script:NowUtc - $script:UnixEpochUtc).TotalSeconds)
$script:SecondsInDay = 86400

function Get-ResetHourUtc {
    param([string]$Server)
    if ((Normalize-ServerName $Server) -eq 'EU') { return 3 }
    return 10
}

function Get-ServerDayKey {
    param([string]$Server, [long]$UnixTs)
    $shift = (Get-ResetHourUtc $Server) * 3600
    $shifted = $script:UnixEpochUtc.AddSeconds($UnixTs - $shift)
    return [int]($shifted.Year * 10000 + $shifted.Month * 100 + $shifted.Day)
}

function Get-SecondsUntilNextReset {
    param([string]$Server, [long]$UnixTs)
    $shift = (Get-ResetHourUtc $Server) * 3600
    $rem = ($UnixTs - $shift) % $script:SecondsInDay
    if ($rem -lt 0) { $rem += $script:SecondsInDay }
    $secs = $script:SecondsInDay - $rem
    if ($secs -le 0) { $secs = $script:SecondsInDay }
    return [long]$secs
}

function Get-DaysBetweenKeys {
    param([int]$NewerKey, [int]$OlderKey)
    if ($NewerKey -lt 10000101 -or $OlderKey -lt 10000101) { return 9999 }
    if ($NewerKey -eq $OlderKey) { return 0 }
    try {
        $dNew = [DateTime]::new([int][Math]::Floor($NewerKey / 10000), [int]([Math]::Floor(($NewerKey % 10000) / 100)), [int]($NewerKey % 100))
        $dOld = [DateTime]::new([int][Math]::Floor($OlderKey / 10000), [int]([Math]::Floor(($OlderKey % 10000) / 100)), [int]($OlderKey % 100))
        return [int]($dNew - $dOld).Days
    } catch {
        return 9999
    }
}

function Format-DayKey {
    param([int]$DayKey, [string]$DateFormat)
    if ($DayKey -le 0) { return '' }
    $m = [int][Math]::Floor(($DayKey % 10000) / 100)
    $d = [int]($DayKey % 100)
    if ($DateFormat -eq 'DD/MM') { return ('{0:D2}/{1:D2}' -f $d, $m) }
    return ('{0:D2}/{1:D2}' -f $m, $d)
}

function Format-FullDayKey {
    param([int]$DayKey)
    if ($DayKey -lt 10000101) { return '' }
    $y = [int][Math]::Floor($DayKey / 10000)
    $m = [int][Math]::Floor(($DayKey % 10000) / 100)
    $d = [int]($DayKey % 100)
    return ('{0:D4}-{1:D2}-{2:D2}' -f $y, $m, $d)
}

function Format-LocalDateTime {
    param([double]$UnixTs, [string]$DateFormat, [bool]$Compact = $false)
    if ($UnixTs -le 0 -or [double]::IsNaN($UnixTs) -or [double]::IsInfinity($UnixTs)) { return '' }
    $local = $script:UnixEpochUtc.AddSeconds($UnixTs).ToLocalTime()
    $first = $local.Month
    $second = $local.Day
    if ($DateFormat -eq 'DD/MM') { $first = $local.Day; $second = $local.Month }
    if ($Compact) { return ('{0:D2}{1:D2} {2:D2}{3:D2}' -f $first, $second, $local.Hour, $local.Minute) }
    return ('{0:D2}/{1:D2} {2:D2}:{3:D2}' -f $first, $second, $local.Hour, $local.Minute)
}

function Format-DetailedCountdown {
    param([double]$Seconds)
    if ($Seconds -le 0) { return 'Ready now' }
    $h = [int][Math]::Floor($Seconds / 3600)
    $m = [int][Math]::Floor(($Seconds % 3600) / 60)
    if ($h -gt 0) { return ('{0}h {1:D2}m' -f $h, $m) }
    return ('{0}m' -f [Math]::Max(1, $m))
}

# Exact DailyTracker color palette
$script:Palette = @{
    DONE          = '#1F8529'
    READY_TURN_IN = '#CC5C12'
    STARTED_NOW   = '#B8941F'
    STARTED_OLD   = '#8F577A'
    MAX           = '#1A8A9E'
    ENOUGH        = '#38617A'
    LOW_LEVEL     = '#8F248F'
    DO_THIS       = '#AD474D'
    MAIL_WARN     = '#BD9E1A'
    MAIL_CRIT     = '#BD2424'
    NA            = '#242429'
    NEUTRAL       = '#2E3038'
}
$script:TextNormal = '#F2F2F2'
$script:TextDim    = '#94949E'
$script:TextReady  = '#F2EB8C'
$script:TextNA     = '#B84BB8'

$script:CraftSegmentsOrder = @(
    @{ key = 'blacksmithing'; letter = 'B' },
    @{ key = 'clothing';      letter = 'C' },
    @{ key = 'woodworking';   letter = 'W' },
    @{ key = 'jewelry';       letter = 'J' },
    @{ key = 'alchemy';       letter = 'A' },
    @{ key = 'enchanting';    letter = 'E' },
    @{ key = 'provisioning';  letter = 'P' }
)

$script:ResearchStationOrder = @(
    @{ key = 'blacksmithing'; short = 'B'; label = 'Blacksmithing' },
    @{ key = 'clothing';      short = 'C'; label = 'Clothing' },
    @{ key = 'woodworking';   short = 'W'; label = 'Woodworking' },
    @{ key = 'jewelry';       short = 'J'; label = 'Jewelry' }
)

$script:ResearchOptionalTraits = @(
    @{ key = 'nirnhoned';    shortLabel = 'Nirnhoned' },
    @{ key = 'triune';       shortLabel = 'Triune' },
    @{ key = 'swift';        shortLabel = 'Swift' },
    @{ key = 'protective';   shortLabel = 'Protective' },
    @{ key = 'bloodthirsty'; shortLabel = 'Bloodthirsty' },
    @{ key = 'harmony';      shortLabel = 'Harmony' },
    @{ key = 'infused';      shortLabel = 'Infused' }
)

$script:DefaultOptionalTraits = @{
    nirnhoned  = $true
    triune     = $true
    swift      = $true
    protective = $true
}

$script:CompanionCatalog = @(
    @{ key = 'bastian';  letter = 'B'; name = 'Bastian Hallix';      perk = 'Upgraded looted potions' },
    @{ key = 'mirri';    letter = 'M'; name = 'Mirri Elendis';       perk = 'Bonus treasure chest loot' },
    @{ key = 'ember';    letter = 'E'; name = 'Ember';               perk = 'Hidden pickpocket wallets' },
    @{ key = 'isobel';   letter = 'I'; name = 'Isobel Veloise';      perk = 'Bonus World Boss packs' },
    @{ key = 'sharp';    letter = 'S'; name = 'Sharp-as-Night';      perk = 'Faster fishing & trophy fish' },
    @{ key = 'azandar';  letter = 'A'; name = 'Azandar al-Cybiades'; perk = 'Research portfolios in containers' },
    @{ key = 'tanlorin'; letter = 'T'; name = 'Tanlorin';            perk = 'Lockpicking time & force chance' },
    @{ key = 'zerith';   letter = 'Z'; name = 'Zerith-var';          perk = 'Highlights heavy sacks' }
)

$script:SeasonalHolidayEvents = @{
    evt_witches_crow       = $true
    evt_witches_hollowjack = $true
    evt_old_life           = $true
    evt_new_life           = $true
    evt_nl_castle_charm    = $true
    evt_nl_fish_boon       = $true
    evt_nl_five_clawed     = $true
    evt_nl_lava_foot       = $true
    evt_nl_mud_ball        = $true
    evt_nl_signal_fire     = $true
    evt_nl_snow_bear       = $true
    evt_nl_stonetooth      = $true
    evt_nl_war_orphan      = $true
    evt_nl_betnikh         = $true
    evt_nl_cold_war        = $true
    evt_nl_desert_sea      = $true
    evt_nl_dragons_hoard   = $true
    evt_nl_food            = $true
    evt_nl_dakoi           = $true
    evt_nl_garth           = $true
    evt_nl_mudman          = $true
    evt_jesters            = $true
    evt_jubilee            = $true
    evt_zenithar           = $true
    evt_whitestrake        = $true
    evt_undaunted_event    = $true
    evt_pan_tamriel        = $true
}

$script:CanonicalEventRows = @(
    @{ id = 'evt_cyro_bruma';         label = 'Event: Bruma' },
    @{ id = 'evt_cyro_cheydinhal';    label = 'Event: Cheydinhal' },
    @{ id = 'evt_cyro_chorrol';       label = 'Event: Chorrol' },
    @{ id = 'evt_cyro_cropsford';     label = 'Event: Cropsford' },
    @{ id = 'evt_cyro_vlastarus';     label = 'Event: Vlastarus' },
    @{ id = 'evt_imperial_city';      label = 'Event: Imperial City' },
    @{ id = 'evt_witches_crow';       label = 'Event: Crowborne Horror' },
    @{ id = 'evt_witches_hollowjack'; label = 'Event: Hollowjack' },
    @{ id = 'evt_old_life';           label = 'Event: Old Life' },
    @{ id = 'evt_nl_castle_charm';    label = 'Breda: Castle Charm' },
    @{ id = 'evt_nl_fish_boon';       label = 'Breda: Fish Boon Feast' },
    @{ id = 'evt_nl_five_clawed';     label = 'Breda: Five-Clawed Guile' },
    @{ id = 'evt_nl_lava_foot';       label = 'Breda: Lava Foot Stomp' },
    @{ id = 'evt_nl_mud_ball';        label = 'Breda: Mud Ball Merriment' },
    @{ id = 'evt_nl_signal_fire';     label = 'Breda: Signal Fire Sprint' },
    @{ id = 'evt_nl_snow_bear';       label = 'Breda: Snow Bear Plunge' },
    @{ id = 'evt_nl_stonetooth';      label = 'Breda: Stonetooth Bash' },
    @{ id = 'evt_nl_war_orphan';      label = "Breda: War Orphan's Sojourn" },
    @{ id = 'evt_nl_betnikh';         label = "Anicus: Betnikh's Boon" },
    @{ id = 'evt_nl_cold_war';        label = 'Anicus: Cold War' },
    @{ id = 'evt_nl_desert_sea';      label = 'Anicus: Desert and the Sea' },
    @{ id = 'evt_nl_dragons_hoard';   label = "Anicus: Dragon's Hoard" },
    @{ id = 'evt_nl_food';            label = 'Anicus: Food for New Life' },
    @{ id = 'evt_nl_dakoi';           label = 'Anicus: Hunt for Dakoi' },
    @{ id = 'evt_nl_garth';           label = 'Anicus: Judgment of Garth' },
    @{ id = 'evt_nl_mudman';          label = 'Anicus: The Mudman' },
    @{ id = 'evt_jesters';            label = "Event: Jester's Festival" },
    @{ id = 'evt_jubilee';            label = 'Event: Anniversary Jubilee' },
    @{ id = 'evt_zenithar';           label = 'Event: Zeal of Zenithar' }
)

# ------------------------------------------------------------------------------
# Parse SavedVariables & Extract Settings
# ------------------------------------------------------------------------------

$root = Parse-LuaSavedVariables -Text $svText -RootVarName 'DailyTrackerData'
$settings = Get-Val $root 'settings' (New-Object System.Collections.Hashtable)
$servers = Get-Val $root 'servers' (New-Object System.Collections.Hashtable)

$dateFormat = if ((Get-Str $settings 'dateFormat' 'MM/DD') -eq 'DD/MM') { 'DD/MM' } else { 'MM/DD' }
$warnDays = [int](Get-Num $settings 'mailWarnDays' 7)
$critDays = [int](Get-Num $settings 'mailCriticalDays' 3)
$lookbackDays = [int](Get-Num $settings 'lookbackDays' 14)
$showAllRows = Get-Bool $settings 'showAllRows' $false
$showMaxedSkillRows = Get-Bool $settings 'showMaxedSkillRows' $false
$alertVanityMail = Get-Bool $settings 'alertVanityMail' $true
$alertVanityLogin = Get-Bool $settings 'alertVanityLogin' $false

$primaryAccounts = Get-Val $settings 'primaryAccounts' (New-Object System.Collections.Hashtable)
$alternateAccounts = Get-Val $settings 'alternateAccounts' (New-Object System.Collections.Hashtable)
$hiddenTabs = Get-Val $settings 'hiddenTabs' (New-Object System.Collections.Hashtable)
$hiddenCharCols = Get-Val $settings 'hiddenCharCols' (New-Object System.Collections.Hashtable)
$hiddenRows = Get-Val $settings 'hiddenRows' (New-Object System.Collections.Hashtable)
$hiddenTodoRows = Get-Val $settings 'hiddenTodoRows' (New-Object System.Collections.Hashtable)
$pinnedRows = Get-Val $settings 'pinnedRows' (New-Object System.Collections.Hashtable)
$pinnedRowLabels = Get-Val $settings 'pinnedRowLabels' (New-Object System.Collections.Hashtable)
$vanityAccountOrder = Get-Val $settings 'vanityAccountOrder' (New-Object System.Collections.Hashtable)
$tabOrderSaved = Get-SeqList (Get-Val $settings 'tabOrder' $null)
$sectionOrderSaved = Get-SeqList (Get-Val $settings 'sectionOrder' $null)

$rawDefaultOptJewelry = Get-Val $settings 'defaultOptionalJewelryTraits' $null
if (Is-Table $rawDefaultOptJewelry) {
    $effectiveDefaultOptionalTraits = @{ nirnhoned = $true }
    foreach ($jk in @('triune', 'swift', 'protective', 'bloodthirsty', 'harmony', 'infused')) {
        if ((Get-Val $rawDefaultOptJewelry $jk $false) -eq $true) {
            $effectiveDefaultOptionalTraits[$jk] = $true
        }
    }
} else {
    $effectiveDefaultOptionalTraits = $script:DefaultOptionalTraits
}

function Get-AccountTier {
    param([string]$AccountName)
    $norm = Normalize-AccountName $AccountName
    if ($norm -eq '') { return 'vanity' }
    if ((Get-Val $primaryAccounts $norm $false) -eq $true) { return 'primary' }
    if ((Get-Val $alternateAccounts $norm $false) -eq $true) { return 'alternate' }
    return 'vanity'
}

function Build-RankMap {
    param($OrderTable)
    $rank = @{}
    $seq = Get-SeqList $OrderTable
    $idx = 1
    foreach ($a in $seq) {
        $n = Normalize-AccountName ([string]$a)
        if ($n -ne '' -and -not $rank.ContainsKey($n)) {
            $rank[$n] = $idx
            $idx++
        }
    }
    return $rank
}

$primaryRank = Build-RankMap (Get-Val $settings 'primaryAccountOrder' $null)
$alternateRank = Build-RankMap (Get-Val $settings 'alternateAccountOrder' $null)

function Is-RowHidden { param([string]$RowId); return (-not $showAllRows) -and ((Get-Val $hiddenRows $RowId $false) -eq $true) }
function Is-RowPinned { param([string]$RowId); return ((Get-Val $pinnedRows $RowId $false) -eq $true) }
function Is-TodoRowHidden { param([string]$RowId); return ((Get-Val $hiddenTodoRows $RowId $false) -eq $true) }
function Is-TabHidden { param([string]$TabId); return ((Get-Val $hiddenTabs $TabId $false) -eq $true) }
function Is-CharColHidden {
    param([string]$Server, [string]$AccountName, [string]$CharId)
    $normAcct = Normalize-AccountName $AccountName
    $k = '{0}:{1}:{2}' -f $Server, $normAcct, $CharId
    return ((Get-Val $hiddenCharCols $k $false) -eq $true)
}

function Is-SeasonalHolidayEvent {
    param([string]$EvtKey)
    if ($script:SeasonalHolidayEvents.ContainsKey($EvtKey)) { return $true }
    return ($EvtKey.StartsWith('evt_holiday_') -or $EvtKey.StartsWith('evt_nl_'))
}

function Get-SeasonalFestivalGroup {
    param([string]$EvtKey)
    if ($EvtKey -eq 'evt_new_life' -or $EvtKey -eq 'evt_old_life' -or $EvtKey.StartsWith('evt_nl_')) {
        return 'new_life'
    }
    if ($EvtKey -eq 'evt_witches_crow' -or $EvtKey -eq 'evt_witches_hollowjack') {
        return 'witches'
    }
    return $EvtKey
}

function Get-OrderedCharIds {
    param($AcctRec)
    $order = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    $chars = Get-Val $AcctRec 'characters' $null
    if (-not (Is-Table $chars)) { return ,$order }
    foreach ($cid in (Get-SeqList (Get-Val $AcctRec 'charOrder' $null))) {
        $s = [string]$cid
        if ($s -ne '' -and -not $seen.ContainsKey($s) -and (Is-Table (Get-Val $chars $s $null))) {
            $seen[$s] = $true
            [void]$order.Add($s)
        }
    }
    $extras = New-Object System.Collections.Generic.List[object]
    foreach ($cid in $chars.Keys) {
        $s = [string]$cid
        if (-not $seen.ContainsKey($s) -and (Is-Table $chars[$cid])) {
            $cRec = $chars[$cid]
            [void]$extras.Add([PSCustomObject]@{ Id = $s; Name = (Get-Str $cRec 'name' $s).ToLowerInvariant() })
        }
    }
    foreach ($item in ($extras | Sort-Object Name, Id)) {
        [void]$order.Add($item.Id)
    }
    return ,$order
}

function Get-OrderedVanityAccounts {
    param([string]$Server, [string[]]$AccountKeys)
    $present = @{}
    foreach ($k in $AccountKeys) { $present[$k] = $true }
    $result = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    $savedSrv = Get-Val $vanityAccountOrder $Server $null
    foreach ($raw in (Get-SeqList $savedSrv)) {
        $n = Normalize-AccountName ([string]$raw)
        if ($n -ne '' -and $present.ContainsKey($n) -and -not $seen.ContainsKey($n)) {
            $seen[$n] = $true
            [void]$result.Add($n)
        }
    }
    $extras = @($AccountKeys | Where-Object { -not $seen.ContainsKey($_) } | Sort-Object)
    foreach ($k in $extras) { [void]$result.Add($k) }
    return ,$result.ToArray()
}

# ------------------------------------------------------------------------------
# Override & Quest Helpers
# ------------------------------------------------------------------------------

function Get-ActiveOverride {
    param($Rec, [string]$RowId, [int]$TodayKey)
    $ovs = Get-Val $Rec 'overrides' $null
    if (-not (Is-Table $ovs)) { return $null }
    $ov = Get-Val $ovs $RowId $null
    if (-not (Is-Table $ov)) { return $null }
    $doThis = Get-Bool $ov 'doThis' $false
    $manualNA = Get-Bool $ov 'manualNA' $false
    $mDone = Get-NullableNum $ov 'manualDoneDay'
    if ($null -ne $mDone -and [int]$mDone -lt $TodayKey) { $mDone = $null }
    if (-not $doThis -and -not $manualNA -and $null -eq $mDone) { return $null }
    return [PSCustomObject]@{ doThis = $doThis; manualNA = $manualNA; manualDoneDay = $mDone }
}

function Has-ActiveQuestEntry {
    param($Entry)
    if (-not (Is-Table $Entry)) { return $false }
    if (Get-Bool $Entry 'hasActiveQuest' $false) { return $true }
    $aq = Get-Val $Entry 'activeQuests' $null
    return ((Is-Table $aq) -and $aq.Count -gt 0)
}

function Is-QuestReadyToTurnIn {
    param($Entry)
    if (-not (Is-Table $Entry)) { return $false }
    if (Get-Bool $Entry 'readyToTurnIn' $false) { return $true }
    $rq = Get-Val $Entry 'readyQuests' $null
    return ((Is-Table $rq) -and $rq.Count -gt 0)
}

function New-Cell {
    param(
        [string]$Text = '',
        [string]$Bg = $script:Palette.NEUTRAL,
        [string]$Fg = $script:TextNormal,
        [string]$Tooltip = ''
    )
    return [PSCustomObject]@{
        text           = $Text
        bg             = $Bg
        fg             = $Fg
        tooltip        = $Tooltip
        segments       = $null
        isDoneToday    = $false
        isMaxed        = $false
        isUnavailable  = $false
        isReadyTurnIn  = $false
        isDoThisActive = $false
        isBlank        = $false
    }
}

function Apply-ManualOverrides {
    param($Cell, $Rec, [string]$RowId, [int]$TodayKey)
    $ov = Get-ActiveOverride $Rec $RowId $TodayKey
    if ($null -eq $ov) { return $Cell }
    if ($ov.manualNA) {
        $Cell.text = 'N/A'
        $Cell.bg = $script:Palette.NA
        $Cell.fg = $script:TextNA
        $Cell.segments = $null
        $Cell.tooltip = ($Cell.tooltip + "`n(Manual N/A override)").Trim()
        $Cell.isDoneToday = $false
        $Cell.isMaxed = $false
        $Cell.isReadyTurnIn = $false
        return $Cell
    }
    if ($null -ne $ov.manualDoneDay -and [int]$ov.manualDoneDay -ge $TodayKey) {
        $Cell.text = Format-DayKey ([int]$ov.manualDoneDay) $dateFormat
        $Cell.bg = $script:Palette.DONE
        $Cell.fg = $script:TextNormal
        $Cell.segments = $null
        $Cell.tooltip = ($Cell.tooltip + "`n(Manually marked done today)").Trim()
        $Cell.isDoneToday = $true
        $Cell.isMaxed = $false
        $Cell.isReadyTurnIn = $false
        return $Cell
    }
    $availForDoThis = (-not $Cell.isDoneToday) -and (-not $Cell.isMaxed) -and (-not $Cell.isUnavailable) -and ($Cell.bg -ne $script:Palette.NA)
    if ($ov.doThis -and $availForDoThis) {
        $Cell.bg = $script:Palette.DO_THIS
        $Cell.isDoThisActive = $true
        if ($null -eq $Cell.segments) { $Cell.fg = $script:TextNormal }
        $Cell.tooltip = ($Cell.tooltip + "`nFlagged: DO THIS").Trim()
    }
    return $Cell
}

# ------------------------------------------------------------------------------
# Mail & Account Alerts Evaluators
# ------------------------------------------------------------------------------

function Get-EffectiveMailExpiry {
    param($AcctRec)
    if (-not (Is-Table $AcctRec)) { return [PSCustomObject]@{ expTs = $null; isInferred = $false; detail = ''; subDay = $false } }
    $realExp = Get-NullableNum $AcctRec 'mailEarliestExpiresAt'
    $infExp = Get-NullableNum $AcctRec 'mailInferredExpiresAt'
    $subDay = Get-Bool $AcctRec 'mailSubDayAtScan' $false
    if ($null -ne $realExp -and $null -ne $infExp) {
        if ($infExp -lt $realExp) {
            return [PSCustomObject]@{ expTs = $infExp; isInferred = $true; detail = (Get-Str $AcctRec 'mailInferredFromChar' 'alt'); subDay = $false }
        }
        return [PSCustomObject]@{ expTs = $realExp; isInferred = $false; detail = (Get-Str $AcctRec 'mailEarliestSubject' ''); subDay = $subDay }
    } elseif ($null -ne $realExp) {
        return [PSCustomObject]@{ expTs = $realExp; isInferred = $false; detail = (Get-Str $AcctRec 'mailEarliestSubject' ''); subDay = $subDay }
    } elseif ($null -ne $infExp) {
        return [PSCustomObject]@{ expTs = $infExp; isInferred = $true; detail = (Get-Str $AcctRec 'mailInferredFromChar' 'alt'); subDay = $false }
    }
    return [PSCustomObject]@{ expTs = $null; isInferred = $false; detail = ''; subDay = $false }
}

function Format-MailExpiry {
    param([double]$DaysLeft, [bool]$IsInferred, [bool]$IsSubDay)
    $prefix = if ($IsInferred) { '~' } else { '' }
    if ($DaysLeft -le 0) { return [PSCustomObject]@{ label = ($prefix + 'EXP!'); level = 'crit' } }
    if ($DaysLeft -lt 1 -or $IsSubDay) { return [PSCustomObject]@{ label = ($prefix + '<1d'); level = 'crit' } }
    $disp = [int][Math]::Ceiling($DaysLeft)
    $lbl = '{0}{1}d' -f $prefix, $disp
    if ($disp -le $critDays) { return [PSCustomObject]@{ label = $lbl; level = 'crit' } }
    if ($disp -le $warnDays) { return [PSCustomObject]@{ label = $lbl; level = 'warn' } }
    return [PSCustomObject]@{ label = $lbl; level = 'ok' }
}

function Get-AllAccountAlerts {
    $alerts = New-Object System.Collections.Generic.List[object]
    foreach ($srvKey in $servers.Keys) {
        $server = [string]$srvKey
        if ($server -eq 'PTS') { continue }
        $srvRec = $servers[$srvKey]
        if (-not (Is-Table $srvRec)) { continue }
        $accts = Get-Val $srvRec 'accounts' $null
        if (-not (Is-Table $accts)) { continue }
        $todayKey = Get-ServerDayKey $server $script:NowTs

        foreach ($acctKeyObj in $accts.Keys) {
            $acctKey = [string]$acctKeyObj
            $acctRec = $accts[$acctKeyObj]
            if (-not (Is-Table $acctRec)) { continue }
            $chars = Get-Val $acctRec 'characters' $null
            $hasChars = (Is-Table $chars) -and ($chars.Count -gt 0)
            $lastLoginDay = Get-NullableNum $acctRec 'lastLoginDay'
            $hasLogin = ($null -ne $lastLoginDay) -or ((Get-Num $acctRec 'lastLoginTime' 0) -gt 0)
            if (-not $hasChars -and -not $hasLogin) { continue }

            $tier = Get-AccountTier $acctKey
            $disp = Get-Str $acctRec 'displayName' (Get-Str $acctRec 'account' $acctKey)
            $shortAcct = $disp.TrimStart('@')

            if ($tier -ne 'vanity' -or $alertVanityMail) {
                $m = Get-EffectiveMailExpiry $acctRec
                if ($null -ne $m.expTs) {
                    $daysLeft = ($m.expTs - $script:NowTs) / $script:SecondsInDay
                    $fmt = Format-MailExpiry $daysLeft $m.isInferred $m.subDay
                    if ($fmt.level -eq 'crit') {
                        [void]$alerts.Add([PSCustomObject]@{ severity = 1; sortKey = $daysLeft; kind = 'crit'; text = ('MAIL {0}({1}): {2}' -f $shortAcct, $server, $fmt.label) })
                    } elseif ($fmt.level -eq 'warn') {
                        [void]$alerts.Add([PSCustomObject]@{ severity = 2; sortKey = $daysLeft; kind = 'warn'; text = ('Mail {0}({1}): {2}' -f $shortAcct, $server, $fmt.label) })
                    }
                } else {
                    $unread = [int](Get-Num $acctRec 'mailUnreadCount' 0)
                    if ($unread -gt 0) {
                        [void]$alerts.Add([PSCustomObject]@{ severity = 2; sortKey = 999.0; kind = 'warn'; text = ('Mail {0}({1}): {2} unread' -f $shortAcct, $server, $unread) })
                    }
                }
            }

            if ($tier -ne 'vanity' -or $alertVanityLogin) {
                if ($null -eq $lastLoginDay -or [int]$lastLoginDay -lt $todayKey) {
                    [void]$alerts.Add([PSCustomObject]@{ severity = 3; sortKey = 9999.0; kind = 'login'; text = ('Login {0}({1})' -f $shortAcct, $server) })
                }
            }
        }
    }
    return ,(@($alerts | Sort-Object severity, sortKey, text))
}

# ------------------------------------------------------------------------------
# Cell Evaluators (Exact Parity with CellEvaluators.lua)
# ------------------------------------------------------------------------------

function Get-EffectiveOptionalTraits {
    param($CharRec, [bool]$IsFirstPrimaryOrAlt)
    $custom = Get-Val $CharRec 'researchOptionalTraits' $null
    if (Is-Table $custom) { return $custom }
    if ($IsFirstPrimaryOrAlt) { return @{} }
    return $effectiveDefaultOptionalTraits
}

function Compute-CraftTraitSummary {
    param($CraftRec, [long]$NowTs, [bool]$CollectActive, $OptionalTraits)
    $stillActive = New-Object System.Collections.Generic.List[double]
    $latestFinish = $null
    $completedSinceSnap = 0
    $completedReqSinceSnap = 0
    $activeFinishes = Get-SeqList (Get-Val $CraftRec 'activeFinishes' $null)
    $activeTraitsTable = Get-Val $CraftRec 'activeFinishTraits' $null
    $hasActiveTraits = Is-Table $activeTraitsTable

    for ($idx = 0; $idx -lt $activeFinishes.Count; $idx++) {
        $rawTs = $activeFinishes[$idx]
        if ($rawTs -is [int] -or $rawTs -is [long] -or $rawTs -is [double]) {
            $finTs = [double]$rawTs
            if ($finTs -gt $NowTs) {
                if ($CollectActive) {
                    [void]$stillActive.Add($finTs)
                    if ($null -eq $latestFinish -or $finTs -gt $latestFinish) { $latestFinish = $finTs }
                }
            } else {
                $completedSinceSnap++
                if ($hasActiveTraits) {
                    $tKey = [string](Get-Val $activeTraitsTable ([long]($idx + 1)) '')
                    $isOptDone = ($tKey -ne '' -and (Get-Val $OptionalTraits $tKey $false) -eq $true)
                    if (-not $isOptDone) { $completedReqSinceSnap++ }
                }
            }
        }
    }
    if ($CollectActive -and $stillActive.Count -gt 1) { $stillActive.Sort() }

    $unstarted = [int](Get-Num $CraftRec 'unstarted' 0)
    $totalMissingSnap = [int](Get-Num $CraftRec 'totalMissing' 0)
    $craftMissingNow = [Math]::Max(0, $totalMissingSnap - $completedSinceSnap)
    $missingByTrait = Get-Val $CraftRec 'missingByTrait' $null
    $unstartedByTrait = Get-Val $CraftRec 'unstartedByTrait' $null
    $reqUnstarted = 0
    $craftReqMissingNow = 0

    if ((Is-Table $missingByTrait) -and (Is-Table $unstartedByTrait)) {
        $optMissingSnap = 0
        $optUnstarted = 0
        foreach ($spec in $script:ResearchOptionalTraits) {
            if ((Get-Val $OptionalTraits $spec.key $false) -eq $true) {
                $optMissingSnap += [int](Get-Num $missingByTrait $spec.key 0)
                $optUnstarted += [int](Get-Num $unstartedByTrait $spec.key 0)
            }
        }
        $reqMissingSnap = [Math]::Max(0, $totalMissingSnap - $optMissingSnap)
        $reqUnstarted = [Math]::Max(0, $unstarted - $optUnstarted)
        if ($hasActiveTraits) {
            $craftReqMissingNow = [Math]::Min($craftMissingNow, [Math]::Max(0, $reqMissingSnap - $completedReqSinceSnap))
        } else {
            $activeOptMax = [Math]::Max(0, $optMissingSnap - $optUnstarted)
            $minReqCompleted = [Math]::Max(0, $completedSinceSnap - $activeOptMax)
            $craftReqMissingNow = [Math]::Min($craftMissingNow, [Math]::Max(0, $reqMissingSnap - $minReqCompleted))
        }
    } else {
        if ((Get-Val $OptionalTraits 'nirnhoned' $false) -eq $true) {
            $unstartedNonNirn = [int](Get-Num $CraftRec 'unstartedNonNirnhoned' 0)
            $nonNirnMissingSnap = [int](Get-Num $CraftRec 'nonNirnhonedMissing' 0)
            $nirnMissingSnap = [Math]::Max(0, $totalMissingSnap - $nonNirnMissingSnap)
            $unstartedNirn = [Math]::Max(0, $unstarted - $unstartedNonNirn)
            $activeNirnMax = [Math]::Max(0, $nirnMissingSnap - $unstartedNirn)
            $minNonNirnCompleted = [Math]::Max(0, $completedSinceSnap - $activeNirnMax)
            $reqUnstarted = $unstartedNonNirn
            $craftReqMissingNow = [Math]::Min($craftMissingNow, [Math]::Max(0, $nonNirnMissingSnap - $minNonNirnCompleted))
        } else {
            $reqUnstarted = $unstarted
            $craftReqMissingNow = $craftMissingNow
        }
    }

    return [PSCustomObject]@{
        craftMissingNow    = $craftMissingNow
        craftReqMissingNow = $craftReqMissingNow
        unstarted          = $unstarted
        reqUnstarted       = $reqUnstarted
        stillActive        = $stillActive
        latestFinish       = $latestFinish
    }
}

function Eval-Crafting {
    param($CharRec, [int]$TodayKey, [bool]$HasJewelry, [string]$TodayStr)
    $c = Get-Val $CharRec 'crafting' (New-Object System.Collections.Hashtable)
    $cert = Get-Val $c 'certified' $null
    $done = Get-Val $c 'done' $null
    $started = Get-Val $c 'started' $null
    $ready = Get-Val $c 'ready' $null
    $bankedDone = Get-Val $c 'bankedDone' $null
    $cell = New-Cell

    $certCount = 0; $doneToday = 0; $startedToday = 0; $startedEarlierCount = 0; $startedEarlier = $null; $readyInActive = 0
    foreach ($spec in $script:CraftSegmentsOrder) {
        $k = $spec.key
        if ((Get-Val $cert $k $false) -eq $true -and ($k -ne 'jewelry' -or $HasJewelry)) {
            $certCount++
            $dDay = Get-NullableNum $done $k
            $sDay = Get-NullableNum $started $k
            if ($null -ne $dDay -and [int]$dDay -ge $TodayKey) { $doneToday++ }
            if ($null -ne $sDay) {
                if ([int]$sDay -ge $TodayKey) { $startedToday++ }
                else {
                    $startedEarlierCount++
                    if ($null -eq $startedEarlier -or [int]$sDay -lt $startedEarlier) { $startedEarlier = [int]$sDay }
                }
                if ((Get-Val $ready $k $false) -eq $true) { $readyInActive++ }
            }
        }
    }

    if ($certCount -eq 0) {
        $cell.text = 'N/A'; $cell.bg = $script:Palette.NA; $cell.fg = $script:TextNA
        $cell.tooltip = 'Daily Crafting Writs - No crafting certifications detected.'
        return (Apply-ManualOverrides $cell $CharRec 'crafting' $TodayKey)
    }

    $activeCount = $startedToday + $startedEarlierCount
    $effReady = if ($activeCount -gt 0) { [Math]::Min($readyInActive, $activeCount) } else { 0 }
    $lastDoneDay = Get-NullableNum $c 'lastCompletedDay'

    $tipParts = New-Object System.Collections.Generic.List[string]
    if ($doneToday -ge $certCount -and $activeCount -eq 0) {
        $cell.text = $TodayStr
        $cell.bg = $script:Palette.DONE
        $cell.isDoneToday = $true
    } else {
        $segs = New-Object System.Collections.Generic.List[object]
        foreach ($spec in $script:CraftSegmentsOrder) {
            $k = $spec.key; $sh = $spec.letter
            $isCert = ((Get-Val $cert $k $false) -eq $true)
            $lockedJ = ($k -eq 'jewelry' -and -not $HasJewelry)
            if (-not $isCert -or $lockedJ) {
                [void]$segs.Add([PSCustomObject]@{ text = $sh; bg = $script:Palette.NA; fg = $script:TextDim })
            } else {
                $dDay = Get-NullableNum $done $k
                $sDay = Get-NullableNum $started $k
                $bDay = Get-NullableNum $bankedDone $k
                $isReady = ((Get-Val $ready $k $false) -eq $true)
                $isDone = ($null -ne $dDay -and [int]$dDay -ge $TodayKey)
                $isBanked = ($null -ne $bDay -and [int]$bDay -ge $TodayKey)
                if ($null -ne $sDay) {
                    if ($isReady) {
                        [void]$segs.Add([PSCustomObject]@{ text = $sh; bg = $script:Palette.READY_TURN_IN; fg = $script:TextNormal })
                        [void]$tipParts.Add(('{0}: Turn In' -f $sh))
                    } elseif ([int]$sDay -ge $TodayKey) {
                        [void]$segs.Add([PSCustomObject]@{ text = $sh; bg = $script:Palette.STARTED_NOW; fg = $script:TextNormal })
                        [void]$tipParts.Add(('{0}: In Progress' -f $sh))
                    } else {
                        [void]$segs.Add([PSCustomObject]@{ text = $sh; bg = $script:Palette.STARTED_OLD; fg = $script:TextNormal })
                        [void]$tipParts.Add(('{0}: Banked {1}' -f $sh, (Format-DayKey ([int]$sDay) $dateFormat)))
                    }
                } elseif ($isDone) {
                    [void]$segs.Add([PSCustomObject]@{ text = $sh; bg = $script:Palette.DONE; fg = $script:TextNormal })
                    [void]$tipParts.Add(('{0}: Done' -f $sh))
                } else {
                    [void]$segs.Add([PSCustomObject]@{ text = $sh; bg = $script:Palette.NEUTRAL; fg = $script:TextDim })
                    $note = if ($isBanked) { 'Avail (banked done)' } else { 'Pending' }
                    [void]$tipParts.Add(('{0}: {1}' -f $sh, $note))
                }
            }
        }
        $cell.segments = $segs
        if ($effReady -gt 0) { $cell.isReadyTurnIn = $true }
        if ($startedToday -gt 0 -or $doneToday -gt 0) { $cell.text = '{0}/{1} {2}' -f $doneToday, $certCount, $TodayStr }
        elseif ($null -ne $startedEarlier) { $cell.text = '{0}/{1} {2}' -f $doneToday, $certCount, (Format-DayKey $startedEarlier $dateFormat) }
        elseif ($null -ne $lastDoneDay) { $cell.text = Format-DayKey ([int]$lastDoneDay) $dateFormat; $cell.fg = $script:TextDim }
        else { $cell.text = '--'; $cell.fg = $script:TextDim }
    }
    $cell.tooltip = ("Daily Crafting Writs ({0}/{1})`n{2}" -f $doneToday, $certCount, ($tipParts -join '  ')).Trim()
    return (Apply-ManualOverrides $cell $CharRec 'crafting' $TodayKey)
}

function Eval-CraftingLeveled {
    param($CharRec, [int]$TodayKey, [bool]$HasJewelry)
    $cl = Get-Val $CharRec 'craftingLeveled' $null
    $cell = New-Cell
    if (-not (Is-Table $cl) -or $cl.Count -eq 0) {
        $cell.fg = $script:TextDim
        $cell.tooltip = 'Crafting Leveled - Log in to snapshot.'
        return (Apply-ManualOverrides $cell $CharRec 'craft_leveled' $TodayKey)
    }
    $allMax = $true
    $segs = New-Object System.Collections.Generic.List[object]
    $tips = New-Object System.Collections.Generic.List[string]
    [void]$tips.Add('Crafting Leveled (BCWJAEP):')
    foreach ($spec in $script:CraftSegmentsOrder) {
        $info = Get-Val $cl $spec.key (New-Object System.Collections.Hashtable)
        $rank = [int](Get-Num $info 'rank' 0)
        $passive = [int](Get-Num $info 'passive' 0)
        $maxP = [int](Get-Num $info 'maxPassive' 10)
        $skillMaxed = (Get-Bool $info 'skillMaxed' $false) -or ($rank -ge 50)
        $fully = (Get-Bool $info 'fullyLeveled' $false) -or ($skillMaxed -and $passive -ge $maxP)
        if ($spec.key -eq 'jewelry' -and -not $HasJewelry) {
            [void]$segs.Add([PSCustomObject]@{ text = ''; bg = $script:Palette.NA; fg = $script:TextDim })
            [void]$tips.Add('  J: Locked (Summerset/ESO+)')
        } elseif ($fully) {
            [void]$segs.Add([PSCustomObject]@{ text = ''; bg = $script:Palette.MAX; fg = $script:TextNormal })
            [void]$tips.Add(('  {0}: Lv {1}/50 (Passive {2}/{3} - MAX)' -f $spec.letter, $rank, $passive, $maxP))
        } elseif ($skillMaxed) {
            $allMax = $false
            [void]$segs.Add([PSCustomObject]@{ text = $spec.letter.ToLowerInvariant(); bg = $script:Palette.STARTED_NOW; fg = $script:TextNormal })
            [void]$tips.Add(('  {0}: Lv {1}/50 (Passive {2}/{3})' -f $spec.letter, $rank, $passive, $maxP))
        } else {
            $allMax = $false
            [void]$segs.Add([PSCustomObject]@{ text = $spec.letter; bg = $script:Palette.LOW_LEVEL; fg = $script:TextNormal })
            [void]$tips.Add(('  {0}: Lv {1}/50 (Passive {2}/{3})' -f $spec.letter, $rank, $passive, $maxP))
        }
    }
    if ($allMax) {
        $cell.text = 'MAX'; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
    } else {
        $cell.segments = $segs
    }
    $cell.tooltip = ($tips -join "`n")
    return (Apply-ManualOverrides $cell $CharRec 'craft_leveled' $TodayKey)
}

function Eval-TraitResearch {
    param($CharRec, [int]$TodayKey, [long]$NowTs, [bool]$HasJewelry, [bool]$IsFirstPrimaryOrAlt)
    $tr = Get-Val $CharRec 'traitResearch' $null
    $crafts = Get-Val $tr 'crafts' $null
    $optTraits = Get-EffectiveOptionalTraits $CharRec $IsFirstPrimaryOrAlt
    $cell = New-Cell

    if (-not (Is-Table $crafts) -or $crafts.Count -eq 0) {
        $cell.fg = $script:TextDim
        $cell.tooltip = 'Trait Research - Log in to snapshot.'
        return (Apply-ManualOverrides $cell $CharRec 'trait_research' $TodayKey)
    }
    if ((Get-Bool $tr 'allMaxed' $false) -or [int](Get-Num $tr 'totalMissing' 0) -eq 0) {
        $cell.text = 'MAX'; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
        $cell.tooltip = 'Trait Research - All traits researched!'
        return (Apply-ManualOverrides $cell $CharRec 'trait_research' $TodayKey)
    }

    $hasReqOpen = $false
    $segs = New-Object System.Collections.Generic.List[object]
    $earliestReqOpen = $null
    $earliestOptActive = $null
    $latestReqFinish = $null
    $totalMissingNow = 0
    $totalReqMissingNow = 0
    $tips = New-Object System.Collections.Generic.List[string]
    [void]$tips.Add('Trait Research:')

    foreach ($spec in $script:ResearchStationOrder) {
        $c = Get-Val $crafts $spec.key $null
        if ($spec.key -eq 'jewelry' -and -not $HasJewelry) {
            [void]$segs.Add([PSCustomObject]@{ text = ''; bg = $script:Palette.NA; fg = $script:TextDim })
            [void]$tips.Add('  Jewelry: Locked (Summerset/ESO+)')
        } elseif (Is-Table $c) {
            $maxSlots = [Math]::Max(1, [int](Get-Num $c 'maxSlots' 1))
            $sum = Compute-CraftTraitSummary $c $NowTs $true $optTraits
            $totalMissingNow += $sum.craftMissingNow
            $totalReqMissingNow += $sum.craftReqMissingNow
            $optMissing = [Math]::Max(0, $sum.craftMissingNow - $sum.craftReqMissingNow)

            if ($sum.craftMissingNow -eq 0) {
                [void]$segs.Add([PSCustomObject]@{ text = ''; bg = $script:Palette.MAX; fg = $script:TextNormal })
                [void]$tips.Add(('  {0}: MAX' -f $spec.label))
            } elseif ($sum.craftReqMissingNow -eq 0) {
                if ($sum.stillActive.Count -gt 0 -and ($null -eq $earliestOptActive -or $sum.stillActive[0] -lt $earliestOptActive)) {
                    $earliestOptActive = $sum.stillActive[0]
                }
                [void]$segs.Add([PSCustomObject]@{ text = ''; bg = $script:Palette.ENOUGH; fg = $script:TextNormal })
                if ($sum.stillActive.Count -gt 0) {
                    [void]$tips.Add(('  {0}: ENOUGH ({1}/{2} active, {3} opt left, next {4})' -f $spec.label, $sum.stillActive.Count, $maxSlots, $optMissing, (Format-LocalDateTime $sum.stillActive[0] $dateFormat $false)))
                } else {
                    [void]$tips.Add(('  {0}: ENOUGH ({1} optional left)' -f $spec.label, $optMissing))
                }
            } elseif ($sum.reqUnstarted -gt 0 -and $sum.stillActive.Count -lt $maxSlots) {
                $hasReqOpen = $true
                [void]$segs.Add([PSCustomObject]@{ text = $spec.short; bg = $script:Palette.STARTED_NOW; fg = $script:TextNormal })
                [void]$tips.Add(('  {0}: OPEN SLOT ({1}/{2} active, {3} req / {4} opt)' -f $spec.label, $sum.stillActive.Count, $maxSlots, $sum.reqUnstarted, $optMissing))
            } else {
                if ($sum.reqUnstarted -gt 0 -and $sum.stillActive.Count -gt 0) {
                    if ($null -eq $earliestReqOpen -or $sum.stillActive[0] -lt $earliestReqOpen) { $earliestReqOpen = $sum.stillActive[0] }
                    [void]$tips.Add(('  {0}: {1}/{2} active, next slot {3} ({4} req unstarted)' -f $spec.label, $sum.stillActive.Count, $maxSlots, (Format-LocalDateTime $sum.stillActive[0] $dateFormat $false), $sum.reqUnstarted))
                } elseif ($null -ne $sum.latestFinish) {
                    if ($null -eq $latestReqFinish -or $sum.latestFinish -gt $latestReqFinish) { $latestReqFinish = $sum.latestFinish }
                    [void]$tips.Add(('  {0}: Finishing last required ({1})' -f $spec.label, (Format-LocalDateTime $sum.latestFinish $dateFormat $false)))
                }
                [void]$segs.Add([PSCustomObject]@{ text = ''; bg = $script:Palette.DONE; fg = $script:TextNormal })
            }
        } else {
            [void]$segs.Add([PSCustomObject]@{ text = ''; bg = $script:Palette.NA; fg = $script:TextDim })
        }
    }

    if ($totalMissingNow -eq 0) {
        $cell.text = 'MAX'; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
        $cell.tooltip = ($tips -join "`n") + "`nAll accessible traits are researched!"
        return (Apply-ManualOverrides $cell $CharRec 'trait_research' $TodayKey)
    }

    $onlyOptional = ($totalReqMissingNow -eq 0)
    if ($hasReqOpen) {
        $cell.segments = $segs
    } elseif (-not $onlyOptional) {
        if ($null -ne $earliestReqOpen) {
            $cell.text = Format-LocalDateTime $earliestReqOpen $dateFormat $true
            $cell.bg = $script:Palette.DONE
            $cell.isDoneToday = $true
        } elseif ($null -ne $latestReqFinish) {
            $cell.text = Format-LocalDateTime $latestReqFinish $dateFormat $true
            $cell.bg = $script:Palette.DONE
            $cell.isDoneToday = $true
        } else {
            $cell.text = 'READY'; $cell.fg = $script:TextReady
        }
    } else {
        $cell.text = if ($null -ne $earliestOptActive) { Format-LocalDateTime $earliestOptActive $dateFormat $true } else { 'ENOUGH' }
        $cell.bg = $script:Palette.ENOUGH
        $cell.fg = $script:TextNormal
        $cell.isDoneToday = $true
        [void]$tips.Add('ENOUGH: All required traits done (only optional traits remain).')
    }

    $cell.tooltip = ($tips -join "`n")
    return (Apply-ManualOverrides $cell $CharRec 'trait_research' $TodayKey)
}

function Eval-ResearchScroll {
    param($CharRec, [int]$TodayKey, [long]$NowTs, [bool]$HasJewelry, [bool]$IsFirstPrimaryOrAlt)
    $tr = Get-Val $CharRec 'traitResearch' (New-Object System.Collections.Hashtable)
    $rs = Get-Val $CharRec 'researchScroll' (New-Object System.Collections.Hashtable)
    $crafts = Get-Val $tr 'crafts' $null
    $optTraits = Get-EffectiveOptionalTraits $CharRec $IsFirstPrimaryOrAlt
    $hasSnap = (Is-Table $crafts) -and ($crafts.Count -gt 0)
    $accMissing = 0; $accReqMissing = 0
    if ($hasSnap) {
        foreach ($spec in $script:ResearchStationOrder) {
            if ($spec.key -ne 'jewelry' -or $HasJewelry) {
                $c = Get-Val $crafts $spec.key $null
                if (Is-Table $c) {
                    $sum = Compute-CraftTraitSummary $c $NowTs $false $optTraits
                    $accMissing += $sum.craftMissingNow
                    $accReqMissing += $sum.craftReqMissingNow
                }
            }
        }
    }

    $cell = New-Cell
    if ((Get-Bool $tr 'allMaxed' $false) -or ($hasSnap -and $accMissing -eq 0)) {
        $cell.text = 'MAX'; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
        $cell.tooltip = 'Trait Research Scroll - All accessible traits researched.'
        return (Apply-ManualOverrides $cell $CharRec 'research_scroll' $TodayKey)
    }

    $onlyOpt = $hasSnap -and ($accMissing -gt 0) -and ($accReqMissing -eq 0)
    $allReadyAt = Get-NullableNum $rs 'allReadyAt'
    $readyAt = if ($null -ne $allReadyAt) { $allReadyAt } else { Get-Num $rs 'readyAt' 0 }
    $byCraft = Get-Val $rs 'byCraft' $null
    if (Is-Table $byCraft) {
        foreach ($spec in $script:ResearchStationOrder) {
            if ($spec.key -ne 'jewelry' -or $HasJewelry) {
                $ts = Get-Num $byCraft $spec.key 0
                if ($ts -gt $NowTs -and $ts -gt $readyAt) { $readyAt = $ts }
            }
        }
    }

    if ($readyAt -gt $NowTs) {
        $cell.text = Format-LocalDateTime $readyAt $dateFormat $true
        $cell.bg = if ($onlyOpt) { $script:Palette.ENOUGH } else { $script:Palette.DONE }
        $cell.isDoneToday = $true
        $cell.tooltip = ('Research Scroll - Next ready: {0} ({1})' -f (Format-LocalDateTime $readyAt $dateFormat $false), (Format-DetailedCountdown ($readyAt - $NowTs)))
    } elseif ($onlyOpt) {
        $cell.text = 'ENOUGH'; $cell.bg = $script:Palette.ENOUGH; $cell.fg = $script:TextNormal; $cell.isDoneToday = $true
        $cell.tooltip = 'Research Scroll - ENOUGH (only optional traits remain).'
    } else {
        $cell.text = 'READY'; $cell.fg = $script:TextReady
        $cell.tooltip = 'Research Scroll - Ready to use now.'
    }
    return (Apply-ManualOverrides $cell $CharRec 'research_scroll' $TodayKey)
}

function Eval-Riding {
    param($CharRec, [int]$TodayKey, [long]$NowTs, [string]$TodayStr)
    $r = Get-Val $CharRec 'riding' $null
    $hasData = Is-Table $r
    $spd = [int](Get-Num $r 'speed' 0); $sta = [int](Get-Num $r 'stamina' 0); $cap = [int](Get-Num $r 'capacity' 0)
    $mSpd = [Math]::Max(1, [int](Get-Num $r 'maxSpeed' 60))
    $mSta = [Math]::Max(1, [int](Get-Num $r 'maxStamina' 60))
    $mCap = [Math]::Max(1, [int](Get-Num $r 'maxCapacity' 60))
    $isMaxed = $hasData -and ((Get-Bool $r 'maxed' $false) -or ($spd -ge $mSpd -and $sta -ge $mSta -and $cap -ge $mCap))
    $stats = if ($hasData) { '{0:D2}/{1:D2}/{2:D2}' -f $spd, $sta, $cap } else { '' }
    $trainedDay = Get-NullableNum $r 'trainedDay'
    $nextTrain = Get-Num $r 'nextTrainTime' 0
    $isTrained = $hasData -and (($null -ne $trainedDay -and [int]$trainedDay -ge $TodayKey) -or ($nextTrain -gt $NowTs))

    $cell = New-Cell
    if ($isMaxed) {
        $cell.text = 'MAX'; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
        $cell.tooltip = 'Riding Skills - MAXED (60/60/60)'
    } elseif ($isTrained) {
        $dayStr = if ($null -ne $trainedDay -and [int]$trainedDay -gt $TodayKey) { Format-DayKey ([int]$trainedDay) $dateFormat } else { $TodayStr }
        $cell.text = if ($stats -ne '') { '{0} {1}' -f $dayStr, $stats } else { $dayStr }
        $cell.bg = $script:Palette.DONE; $cell.isDoneToday = $true
        $cell.tooltip = ('Riding - Trained today ({0}) | {1}' -f $dayStr, $stats)
    } else {
        $cell.text = if ($stats -ne '') { 'AVAIL ' + $stats } else { 'AVAIL' }
        $cell.fg = $script:TextReady
        $cell.tooltip = ('Riding - Available to train | {0}' -f $stats)
    }
    return (Apply-ManualOverrides $cell $CharRec 'riding' $TodayKey)
}

function Eval-StandardDailyTask {
    param($CharRec, $TaskRec, [string]$RowId, [int]$TodayKey, [hashtable]$Opts, [string]$TodayStr)
    $title = [string]$Opts.title
    $cell = New-Cell
    $doneDay = Get-NullableNum $TaskRec 'doneDay'
    $isActive = Has-ActiveQuestEntry $TaskRec
    $isReady = $isActive -and (Is-QuestReadyToTurnIn $TaskRec)
    $startedDay = if ($isActive) { Get-NullableNum $TaskRec 'startedDay' } else { $null }

    if ($Opts.ContainsKey('minLevel')) {
        $lvl = [int](Get-Num $CharRec 'level' 1)
        if ($lvl -lt [int]$Opts.minLevel) {
            $cell.text = 'Lv ' + $lvl; $cell.bg = $script:Palette.LOW_LEVEL; $cell.isUnavailable = $true
            $cell.tooltip = ('{0} - Requires Level {1} (Lv {2})' -f $title, $Opts.minLevel, $lvl)
            return (Apply-ManualOverrides $cell $CharRec $RowId $TodayKey)
        }
    }

    if ($Opts.ContainsKey('unlockKey')) {
        $unlocked = if ($Opts.ContainsKey('isUnlocked')) { [bool]$Opts.isUnlocked } else { Get-Bool (Get-Val $CharRec 'unlocks' $null) ([string]$Opts.unlockKey) $false }
        if (-not $unlocked -and $null -eq $doneDay -and $null -eq $startedDay) {
            $cell.text = 'N/A'; $cell.bg = $script:Palette.NA; $cell.fg = $script:TextNA
            $cell.tooltip = ('{0} - Not unlocked' -f $title)
            return (Apply-ManualOverrides $cell $CharRec $RowId $TodayKey)
        }
    }

    $isAvail = if ($Opts.ContainsKey('isAvailable')) { [bool]$Opts.isAvailable } else { $true }
    $qName = Get-Str $TaskRec 'questName' ''
    $qSuffix = if ($qName -ne '') { "`nQuest: " + $qName } else { '' }

    if ($null -ne $doneDay -and [int]$doneDay -ge $TodayKey) {
        $dayStr = if ([int]$doneDay -eq $TodayKey) { $TodayStr } else { Format-DayKey ([int]$doneDay) $dateFormat }
        $cell.bg = $script:Palette.DONE; $cell.isDoneToday = $true
        if ($isActive) { $cell.text = $dayStr + '+'; $cell.fg = $script:TextReady } else { $cell.text = $dayStr }
        $cell.tooltip = ('{0} - Completed today ({1}){2}' -f $title, $dayStr, $qSuffix)
    } elseif ($null -ne $startedDay) {
        $dayStr = if ([int]$startedDay -eq $TodayKey) { $TodayStr } else { Format-DayKey ([int]$startedDay) $dateFormat }
        $cell.text = $dayStr
        if ($isReady -and $isAvail) {
            $cell.bg = $script:Palette.READY_TURN_IN; $cell.isReadyTurnIn = $true
            $cell.tooltip = ('{0} - Ready to turn in! ({1}){2}' -f $title, $dayStr, $qSuffix)
        } elseif ([int]$startedDay -ge $TodayKey) {
            $cell.bg = $script:Palette.STARTED_NOW
            $cell.tooltip = ('{0} - Started today ({1}){2}' -f $title, $dayStr, $qSuffix)
        } else {
            $cell.bg = $script:Palette.STARTED_OLD
            $note = if (-not $isAvail) { ' (Seasonal event not active)' } else { '' }
            $cell.tooltip = ('{0} - Banked quest from {1}{2}{3}' -f $title, $dayStr, $note, $qSuffix)
        }
    } elseif (-not $isAvail) {
        $cell.text = 'N/A'; $cell.bg = $script:Palette.NA; $cell.fg = $script:TextNA; $cell.isUnavailable = $true
        $cell.tooltip = ('{0} - Seasonal event (not currently active)' -f $title)
    } else {
        $cell.text = 'AVAIL'; $cell.fg = $script:TextReady
        $cell.tooltip = ('{0} - Available today' -f $title)
    }
    return (Apply-ManualOverrides $cell $CharRec $RowId $TodayKey)
}

function Eval-DragonguardChest {
    param($CharRec, $AcctRec, [int]$TodayKey, [string]$TodayStr)
    $cell = New-Cell
    $u = Get-Val $CharRec 'unlocks' $null
    $unlocked = Get-Bool $u 'dragonguardChest' $false
    if (-not $unlocked) {
        $cell.text = 'N/A'; $cell.bg = $script:Palette.NA; $cell.fg = $script:TextNA; $cell.isUnavailable = $true
        $prog = Get-NullableNum $u 'dragonguardChestProgress'
        $req = Get-NullableNum $u 'dragonguardChestRequired'
        $pLine = if ($null -ne $prog -and $null -ne $req -and $req -gt 0) { ' ({0}/{1})' -f [int]$prog, [int]$req } else { '' }
        $cell.tooltip = ('Dragonguard Supply Chest - Requires 30 Dragonguard quests{0}' -f $pLine)
        return (Apply-ManualOverrides $cell $CharRec 'dragonguard_chest' $TodayKey)
    }
    $doneDay = Get-NullableNum $AcctRec 'dragonguardChestDoneDay'
    $by = Get-Str $AcctRec 'dragonguardChestLootedBy' ''
    if ($null -ne $doneDay -and [int]$doneDay -ge $TodayKey) {
        $dayStr = if ([int]$doneDay -eq $TodayKey) { $TodayStr } else { Format-DayKey ([int]$doneDay) $dateFormat }
        $cell.text = $dayStr; $cell.bg = $script:Palette.DONE; $cell.isDoneToday = $true
        $cell.tooltip = ('Dragonguard Supply Chest - Looted today ({0}){1}' -f $dayStr, $(if ($by -ne '') { ' by ' + $by } else { '' }))
    } else {
        $cell.text = 'AVAIL'; $cell.fg = $script:TextReady
        $cell.tooltip = 'Dragonguard Supply Chest - Available today (account-wide)'
    }
    return (Apply-ManualOverrides $cell $CharRec 'dragonguard_chest' $TodayKey)
}

function Eval-LFG {
    param($CharRec, [string]$FieldPrefix, [string]$RowId, [string]$Title, [int]$TodayKey, [string]$TodayStr)
    $cell = New-Cell
    $lvl = [int](Get-Num $CharRec 'level' 1)
    if ($lvl -lt 10) {
        $cell.text = 'Lv ' + $lvl; $cell.bg = $script:Palette.LOW_LEVEL; $cell.isUnavailable = $true
        $cell.tooltip = ('{0} - Requires Level 10 (Lv {1})' -f $Title, $lvl)
        return (Apply-ManualOverrides $cell $CharRec $RowId $TodayKey)
    }
    $lfg = Get-Val $CharRec 'lfg' $null
    $doneDay = Get-NullableNum $lfg ($FieldPrefix + 'DoneDay')
    if ($null -ne $doneDay -and [int]$doneDay -ge $TodayKey) {
        $dayStr = if ([int]$doneDay -eq $TodayKey) { $TodayStr } else { Format-DayKey ([int]$doneDay) $dateFormat }
        $cell.text = $dayStr; $cell.bg = $script:Palette.DONE; $cell.isDoneToday = $true
        $cell.tooltip = ('{0} - Claimed today ({1})' -f $Title, $dayStr)
    } else {
        $cell.text = 'AVAIL'; $cell.fg = $script:TextReady
        $cell.tooltip = ('{0} - Daily transmute reward available' -f $Title)
    }
    return (Apply-ManualOverrides $cell $CharRec $RowId $TodayKey)
}

function Eval-CharacterLevel {
    param($CharRec, [int]$TodayKey)
    $lvl = [int](Get-Num $CharRec 'level' 1)
    $cp = [int](Get-Num $CharRec 'cp' 0)
    $cell = New-Cell
    if ($lvl -ge 50) {
        $cell.text = 'MAX'; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
        $cell.tooltip = ('Character Level - Level 50 (CP {0})' -f $cp)
    } else {
        $cell.text = 'Lv ' + $lvl; $cell.bg = $script:Palette.LOW_LEVEL
        $cell.tooltip = ('Character Level - Level {0}/50' -f $lvl)
    }
    return (Apply-ManualOverrides $cell $CharRec 'char_level' $TodayKey)
}

function Eval-Companions {
    param($CharRec, [int]$TodayKey)
    $comps = Get-Val $CharRec 'companions' $null
    $cell = New-Cell
    if (-not (Is-Table $comps) -or $comps.Count -eq 0) {
        $cell.fg = $script:TextDim; $cell.tooltip = 'Companions - Log in to snapshot.'
        return (Apply-ManualOverrides $cell $CharRec 'companions' $TodayKey)
    }
    $unlocked = 0
    $segs = New-Object System.Collections.Generic.List[object]
    $tips = New-Object System.Collections.Generic.List[string]
    [void]$tips.Add('Summonable Companions:')
    foreach ($comp in $script:CompanionCatalog) {
        if ((Get-Val $comps $comp.key $false) -eq $true) {
            $unlocked++
            [void]$segs.Add([PSCustomObject]@{ text = $comp.letter; bg = $script:Palette.DONE; fg = $script:TextNormal })
            [void]$tips.Add(('  {0} ({1}) - Unlocked' -f $comp.name, $comp.letter))
        } else {
            [void]$segs.Add([PSCustomObject]@{ text = ''; bg = $script:Palette.NA; fg = $script:TextDim })
            [void]$tips.Add(('  {0} ({1}) - Locked' -f $comp.name, $comp.letter))
        }
    }
    if ($unlocked -ge $script:CompanionCatalog.Count) {
        $cell.text = 'ALL ({0})' -f $unlocked; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
    } else {
        $cell.segments = $segs
    }
    $cell.tooltip = ($tips -join "`n")
    return (Apply-ManualOverrides $cell $CharRec 'companions' $TodayKey)
}

function Eval-ClassSkills {
    param($CharRec, [int]$TodayKey)
    $s = Get-Val $CharRec 'skills' $null
    $lines = Get-SeqList (Get-Val $s 'classLines' $null)
    $cell = New-Cell
    if (Get-Bool $s 'classMasteryUnlocked' $false) {
        $cell.text = 'MAX'; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
    } elseif ($lines.Count -gt 0) {
        $ranks = @($lines | ForEach-Object { [string][int](Get-Num $_ 'rank' 0) })
        $cell.text = ($ranks -join '/'); $cell.bg = $script:Palette.LOW_LEVEL
    }
    $tips = New-Object System.Collections.Generic.List[string]
    [void]$tips.Add(('Class Skills ({0})' -f (Get-Str $CharRec 'className' '')))
    foreach ($ln in $lines) {
        [void]$tips.Add(('  {0}: Lv {1}/{2}' -f (Get-Str $ln 'name' '?'), [int](Get-Num $ln 'rank' 0), [int](Get-Num $ln 'maxRank' 50)))
    }
    $cell.tooltip = ($tips -join "`n")
    return (Apply-ManualOverrides $cell $CharRec 'skill_class' $TodayKey)
}

function Eval-DualSkillLine {
    param($CharRec, [string]$KeyA, [string]$ShortA, [string]$KeyB, [string]$ShortB, [string]$RowId, [string]$Title, [int]$TodayKey)
    $lines = Get-Val (Get-Val $CharRec 'skills' $null) 'lines' $null
    $a = Get-Val $lines $KeyA $null
    $b = Get-Val $lines $KeyB $null
    $cell = New-Cell
    if (-not ((Get-Bool $a 'discovered' $false) -or (Get-Bool $b 'discovered' $false))) {
        $cell.text = 'N/A'; $cell.bg = $script:Palette.NA; $cell.fg = $script:TextNA
        $cell.tooltip = $Title + ' - Not unlocked'
        return (Apply-ManualOverrides $cell $CharRec $RowId $TodayKey)
    }
    if ((Get-Bool $a 'maxed' $false) -and (Get-Bool $b 'maxed' $false)) {
        $cell.text = 'MAX'; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
    } else {
        $cell.text = '{0}:{1} {2}:{3}' -f $ShortA, [int](Get-Num $a 'rank' 0), $ShortB, [int](Get-Num $b 'rank' 0)
        $cell.bg = $script:Palette.LOW_LEVEL
    }
    $cell.tooltip = ('{0} - {1}: Lv {2}/{3} | {4}: Lv {5}/{6}' -f $Title, $ShortA, [int](Get-Num $a 'rank' 0), [int](Get-Num $a 'maxRank' 10), $ShortB, [int](Get-Num $b 'rank' 0), [int](Get-Num $b 'maxRank' 10))
    return (Apply-ManualOverrides $cell $CharRec $RowId $TodayKey)
}

function Eval-Legerdemain {
    param($CharRec, [int]$TodayKey, [string]$TodayStr)
    $lines = Get-Val (Get-Val $CharRec 'skills' $null) 'lines' $null
    $line = Get-Val $lines 'legerdemain' $null
    $leg = Get-Val $CharRec 'legerdemain' $null
    $cell = New-Cell
    if (-not (Get-Bool $line 'discovered' $false)) {
        $cell.text = 'N/A'; $cell.bg = $script:Palette.NA; $cell.fg = $script:TextNA
        $cell.tooltip = 'Legerdemain - Not unlocked'
        return (Apply-ManualOverrides $cell $CharRec 'skill_legerdemain' $TodayKey)
    }
    $sameDay = ([int](Get-Num $leg 'dayKey' 0) -eq $TodayKey)
    $fUsed = if ($sameDay) { [int](Get-Num $leg 'fenceUsed' 0) } else { 0 }
    $fMax = [Math]::Max(1, [int](Get-Num $leg 'fenceMax' 50))
    $lUsed = if ($sameDay) { [int](Get-Num $leg 'launderUsed' 0) } else { 0 }
    $lMax = [Math]::Max(1, [int](Get-Num $leg 'launderMax' 50))
    $doneDay = Get-NullableNum $leg 'doneDay'
    $doneToday = ($null -ne $doneDay -and [int]$doneDay -ge $TodayKey)
    $rank = [int](Get-Num $line 'rank' 0)
    $maxed = Get-Bool $line 'maxed' $false

    if ($doneToday) {
        $cell.text = if ($maxed) { $TodayStr } else { 'L{0} {1}' -f $rank, $TodayStr }
        $cell.bg = $script:Palette.DONE; $cell.isDoneToday = $true
    } elseif ($maxed) {
        $cell.text = 'MAX'; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
    } elseif ($sameDay -and ($fUsed -gt 0 -or $lUsed -gt 0)) {
        $cell.text = 'L{0} {1}/{2}' -f $rank, ($fUsed + $lUsed), ($fMax + $lMax)
        $cell.bg = $script:Palette.STARTED_NOW
    } else {
        $cell.text = 'Lv ' + $rank; $cell.bg = $script:Palette.LOW_LEVEL
    }
    $cell.tooltip = ('Legerdemain Lv {0}/{1} | Fence {2}/{3} | Launder {4}/{5}' -f $rank, [int](Get-Num $line 'maxRank' 20), $fUsed, $fMax, $lUsed, $lMax)
    return (Apply-ManualOverrides $cell $CharRec 'skill_legerdemain' $TodayKey)
}

function Eval-SkillWithOptionalDaily {
    param($CharRec, [string]$SkillKey, [string]$TaskKey, [string]$RowId, [string]$Title, [int]$TodayKey, [string]$TodayStr)
    $lines = Get-Val (Get-Val $CharRec 'skills' $null) 'lines' $null
    $line = Get-Val $lines $SkillKey $null
    $task = if ($TaskKey -ne '') { Get-Val (Get-Val $CharRec 'tasks' $null) $TaskKey $null } else { $null }
    $cell = New-Cell
    if (-not (Get-Bool $line 'discovered' $false)) {
        $cell.text = 'N/A'; $cell.bg = $script:Palette.NA; $cell.fg = $script:TextNA
        $cell.tooltip = $Title + ' - Not unlocked'
        return (Apply-ManualOverrides $cell $CharRec $RowId $TodayKey)
    }
    $doneDay = Get-NullableNum $task 'doneDay'
    $doneToday = ($null -ne $doneDay -and [int]$doneDay -ge $TodayKey)
    $isActive = Has-ActiveQuestEntry $task
    $isReady = $isActive -and (Is-QuestReadyToTurnIn $task)
    $startedDay = if ($isActive) { Get-NullableNum $task 'startedDay' } else { $null }
    $rank = [int](Get-Num $line 'rank' 0)
    $maxed = Get-Bool $line 'maxed' $false

    if ($doneToday) {
        $suf = if ($isActive) { '+' } else { '' }
        $cell.text = if ($maxed) { 'MAX {0}{1}' -f $TodayStr, $suf } else { 'L{0} {1}{2}' -f $rank, $TodayStr, $suf }
        $cell.bg = $script:Palette.DONE; $cell.isDoneToday = $true
        if ($isActive) { $cell.fg = $script:TextReady }
    } elseif ($null -ne $startedDay) {
        $dayStr = if ([int]$startedDay -eq $TodayKey) { $TodayStr } else { Format-DayKey ([int]$startedDay) $dateFormat }
        $cell.text = if ($maxed) { 'MAX ' + $dayStr } else { 'L{0} {1}' -f $rank, $dayStr }
        if ($isReady) { $cell.bg = $script:Palette.READY_TURN_IN; $cell.isReadyTurnIn = $true }
        elseif ([int]$startedDay -ge $TodayKey) { $cell.bg = $script:Palette.STARTED_NOW }
        else { $cell.bg = $script:Palette.STARTED_OLD }
    } elseif ($maxed) {
        $cell.text = 'MAX'; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
    } else {
        $cell.text = 'Lv ' + $rank; $cell.bg = $script:Palette.LOW_LEVEL
    }
    $cell.tooltip = ('{0} - Lv {1}/{2}' -f $Title, $rank, [int](Get-Num $line 'maxRank' 10))
    return (Apply-ManualOverrides $cell $CharRec $RowId $TodayKey)
}

function Eval-AccountLogin {
    param($AcctRec, [int]$TodayKey, [string]$TodayStr)
    $cell = New-Cell
    $ld = Get-NullableNum $AcctRec 'lastLoginDay'
    if ($null -eq $ld) {
        $cell.text = 'Never'; $cell.fg = $script:TextDim; $cell.tooltip = 'No login recorded'
        return $cell
    }
    $cell.text = if ([int]$ld -eq $TodayKey) { $TodayStr } else { Format-DayKey ([int]$ld) $dateFormat }
    if ([int]$ld -ge $TodayKey) { $cell.bg = $script:Palette.DONE; $cell.isDoneToday = $true }
    $cell.tooltip = ('Last logged in: {0}' -f (Format-FullDayKey ([int]$ld)))
    return $cell
}

function Eval-AccountMail {
    param($AcctRec, [long]$NowTs)
    $cell = New-Cell
    $m = Get-EffectiveMailExpiry $AcctRec
    if ($null -eq $m.expTs) {
        $unread = [int](Get-Num $AcctRec 'mailUnreadCount' 0)
        if ($unread -gt 0) {
            $cell.text = 'Mail({0})' -f $unread; $cell.bg = $script:Palette.MAIL_WARN
            $cell.tooltip = ('{0} unread mail(s)' -f $unread)
        } elseif ($null -ne (Get-Val $AcctRec 'mailLastScanTime' $null) -or [int](Get-Num $AcctRec 'mailCount' -1) -eq 0) {
            $cell.text = 'Clean'; $cell.bg = $script:Palette.DONE
            $cell.tooltip = 'No expiring mail in inbox'
        } else {
            $cell.text = 'Unchecked'; $cell.fg = $script:TextDim
            $cell.tooltip = 'Open mailbox once to scan mail expiration'
        }
        return $cell
    }
    $daysLeft = ($m.expTs - $NowTs) / $script:SecondsInDay
    $fmt = Format-MailExpiry $daysLeft $m.isInferred $m.subDay
    $cell.text = $fmt.label
    if ($fmt.level -eq 'crit') { $cell.bg = $script:Palette.MAIL_CRIT }
    elseif ($fmt.level -eq 'warn') { $cell.bg = $script:Palette.MAIL_WARN }
    else { $cell.bg = $script:Palette.DONE }
    $src = if ($m.isInferred) { 'Inferred hireling mail from ' + $m.detail } else { 'Subject: ' + $m.detail }
    $cell.tooltip = ('Mail expires in {0:F1}d | {1}' -f $daysLeft, $src)
    return $cell
}

function Eval-AccountCompanionBuffs {
    param($AcctRec)
    $buffs = Get-Val $AcctRec 'companionBuffs' $null
    $cell = New-Cell
    if (-not (Is-Table $buffs) -or $buffs.Count -eq 0) {
        $cell.fg = $script:TextDim; $cell.tooltip = 'Companion Keepsake Buffs - Log in to snapshot.'
        return $cell
    }
    $count = 0
    $segs = New-Object System.Collections.Generic.List[object]
    foreach ($comp in $script:CompanionCatalog) {
        if ((Get-Val $buffs $comp.key $false) -eq $true) {
            $count++
            [void]$segs.Add([PSCustomObject]@{ text = $comp.letter; bg = $script:Palette.MAX; fg = $script:TextNormal })
        } else {
            [void]$segs.Add([PSCustomObject]@{ text = ''; bg = $script:Palette.NA; fg = $script:TextDim })
        }
    }
    if ($count -ge $script:CompanionCatalog.Count) {
        $cell.text = 'ALL ({0})' -f $count; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true
    } else {
        $cell.segments = $segs
    }
    $cell.tooltip = ('Permanent Companion Buffs: {0}/{1}' -f $count, $script:CompanionCatalog.Count)
    return $cell
}

function Eval-AccountSetStations {
    param($AcctRec)
    $ss = Get-Val $AcctRec 'setStations' $null
    $stations = Get-Val $ss 'stations' $null
    $cell = New-Cell
    $anyScanned = $false; $allComplete = $true; $maxTotal = 0
    $segs = New-Object System.Collections.Generic.List[object]
    $tips = New-Object System.Collections.Generic.List[string]
    [void]$tips.Add('Grand Master Set Stations:')
    foreach ($spec in $script:ResearchStationOrder) {
        $st = Get-Val $stations $spec.key $null
        $scanned = ((Get-Num $st 'lastScanned' 0) -gt 0)
        $have = [int](Get-Num $st 'unlockedCount' 0)
        $total = [int](Get-Num $st 'totalCount' 0)
        if ($total -gt $maxTotal) { $maxTotal = $total }
        if ($scanned) {
            $anyScanned = $true
            $complete = ($total -gt 0 -and $have -ge $total)
            if (-not $complete) { $allComplete = $false }
            $bg = if ($complete) { $script:Palette.MAX } elseif ($have -gt 0) { $script:Palette.STARTED_NOW } else { $script:Palette.NEUTRAL }
            [void]$segs.Add([PSCustomObject]@{ text = $spec.short; bg = $bg; fg = $script:TextNormal })
            [void]$tips.Add(('  {0}: {1}/{2}' -f $spec.label, $have, $total))
        } else {
            $allComplete = $false
            [void]$segs.Add([PSCustomObject]@{ text = ''; bg = $script:Palette.NA; fg = $script:TextDim })
            [void]$tips.Add(('  {0}: Unscanned' -f $spec.label))
        }
    }
    if (-not $anyScanned) { $cell.text = 'Unscanned'; $cell.fg = $script:TextDim }
    elseif ($allComplete -and $maxTotal -gt 0) { $cell.text = 'ALL ({0})' -f $maxTotal; $cell.bg = $script:Palette.MAX; $cell.isMaxed = $true }
    else { $cell.segments = $segs }
    $cell.tooltip = ($tips -join "`n")
    return $cell
}

# ------------------------------------------------------------------------------
# Build Tabs & Evaluate Grids
# ------------------------------------------------------------------------------

function Is-EventRecRecentlyActive {
    param($EvtRec, [int]$TodayKey)
    if (-not (Is-Table $EvtRec)) { return $false }
    $activeWindow = [Math]::Min([Math]::Max($lookbackDays, 0), 2)
    $accDay = Get-NullableNum $EvtRec 'acceptedDay'
    if ($null -ne $accDay) {
        $age = Get-DaysBetweenKeys $TodayKey ([int]$accDay)
        if ($age -ge 0 -and $age -le $activeWindow) { return $true }
    }
    $doneDay = Get-NullableNum $EvtRec 'doneDay'
    if ($null -ne $doneDay) {
        $age = Get-DaysBetweenKeys $TodayKey ([int]$doneDay)
        if ($age -ge 0 -and $age -le $activeWindow) { return $true }
    }
    return $false
}

function Should-ShowDynamicRow {
    param([hashtable]$ByChar, [object[]]$Chars, [int]$TodayKey, [string]$RowId)
    if (Is-RowPinned $RowId) { return $true }
    foreach ($entry in $ByChar.Values) {
        if ((Has-ActiveQuestEntry $entry) -and $null -ne (Get-NullableNum $entry 'startedDay')) { return $true }
        $dd = Get-NullableNum $entry 'doneDay'
        if ($null -ne $dd -and (Get-DaysBetweenKeys $TodayKey ([int]$dd)) -le $lookbackDays) { return $true }
    }
    foreach ($ch in $Chars) {
        if ($null -ne (Get-ActiveOverride $ch.rec $RowId $TodayKey)) { return $true }
    }
    return $false
}

# Order servers: NA -> EU -> PTS -> extras
$orderedServers = New-Object System.Collections.Generic.List[string]
$seenSrv = @{}
foreach ($ps in @('NA', 'EU', 'PTS')) {
    if ($servers.Contains($ps) -and (Is-Table $servers[$ps])) {
        [void]$orderedServers.Add($ps)
        $seenSrv[$ps] = $true
    }
}
foreach ($sk in ($servers.Keys | ForEach-Object { [string]$_ } | Sort-Object)) {
    if (-not $seenSrv.ContainsKey($sk) -and (Is-Table $servers[$sk])) { [void]$orderedServers.Add($sk) }
}

$tabs = New-Object System.Collections.Generic.List[object]
$vanityTabs = New-Object System.Collections.Generic.List[object]
$BIG_RANK = 1000000

foreach ($server in $orderedServers) {
    $srvRec = $servers[$server]
    $accts = Get-Val $srvRec 'accounts' $null
    if (-not (Is-Table $accts)) { continue }

    $primaries = New-Object System.Collections.Generic.List[object]
    $alternates = New-Object System.Collections.Generic.List[object]
    $vanityAccts = New-Object System.Collections.Generic.List[string]

    foreach ($akObj in $accts.Keys) {
        $ak = [string]$akObj
        $aRec = $accts[$akObj]
        if (-not (Is-Table $aRec)) { continue }
        $chars = Get-Val $aRec 'characters' $null
        $hasChars = (Is-Table $chars) -and ($chars.Count -gt 0)
        if (-not $hasChars -and $null -eq (Get-Val $aRec 'lastLoginDay' $null)) { continue }
        $tier = Get-AccountTier $ak
        $disp = Get-Str $aRec 'displayName' (Get-Str $aRec 'account' $ak)
        if ($tier -eq 'primary') {
            $rk = if ($primaryRank.ContainsKey($ak)) { $primaryRank[$ak] } else { $BIG_RANK }
            [void]$primaries.Add([PSCustomObject]@{ key = $ak; disp = $disp; tier = $tier; rank = $rk })
        } elseif ($tier -eq 'alternate') {
            $rk = if ($alternateRank.ContainsKey($ak)) { $alternateRank[$ak] } else { $BIG_RANK }
            [void]$alternates.Add([PSCustomObject]@{ key = $ak; disp = $disp; tier = $tier; rank = $rk })
        } else {
            [void]$vanityAccts.Add($ak)
        }
    }

    foreach ($item in ($primaries | Sort-Object rank, key)) {
        $tid = '{0}:{1}' -f $server, $item.key
        if (-not (Is-TabHidden $tid)) {
            [void]$tabs.Add([PSCustomObject]@{
                id = $tid; label = ('{0} ({1})' -f $item.disp.TrimStart('@'), $server)
                server = $server; tier = 'primary'; accounts = @($item.key); isVanity = $false
            })
        }
    }
    foreach ($item in ($alternates | Sort-Object rank, key)) {
        $tid = '{0}:{1}' -f $server, $item.key
        if (-not (Is-TabHidden $tid)) {
            [void]$tabs.Add([PSCustomObject]@{
                id = $tid; label = ('{0} ({1})' -f $item.disp.TrimStart('@'), $server)
                server = $server; tier = 'alternate'; accounts = @($item.key); isVanity = $false
            })
        }
    }
    if ($vanityAccts.Count -gt 0) {
        $tid = '{0}:__vanity__' -f $server
        if (-not (Is-TabHidden $tid)) {
            $orderedV = Get-OrderedVanityAccounts $server $vanityAccts.ToArray()
            [void]$vanityTabs.Add([PSCustomObject]@{
                id = $tid; label = ('Vanity ({0})' -f $server)
                server = $server; tier = 'vanity'; accounts = $orderedV; isVanity = $true
            })
        }
    }
}
foreach ($vt in $vanityTabs) { [void]$tabs.Add($vt) }

# Apply saved tabOrder if present
if ($tabOrderSaved.Count -gt 0 -and $tabs.Count -gt 1) {
    $posMap = @{}
    $idx = 1
    foreach ($tid in $tabOrderSaved) {
        $s = [string]$tid
        if ($s -ne '' -and -not $posMap.ContainsKey($s)) { $posMap[$s] = $idx; $idx++ }
    }
    $orderedTabs = New-Object System.Collections.Generic.List[object]
    $canonIdx = 0
    $wrappedTabs = @($tabs | ForEach-Object {
        $canonIdx++
        $p = if ($posMap.ContainsKey($_.id)) { $posMap[$_.id] } else { 100000 + $canonIdx }
        [PSCustomObject]@{ pos = $p; tab = $_ }
    })
    foreach ($w in ($wrappedTabs | Sort-Object pos)) { [void]$orderedTabs.Add($w.tab) }
    $tabs = $orderedTabs
}

# Build each tab's evaluated rows & TO DO summary
$evaluatedTabs = New-Object System.Collections.Generic.List[object]
$defaultSecOrder = @('_sec_crafting', '_sec_daily', '_sec_events', '_sec_zones', '_sec_skills', '_sec_account')
$secOrder = New-Object System.Collections.Generic.List[string]
$seenSec = @{}
foreach ($sid in $sectionOrderSaved) {
    $s = [string]$sid
    if ($s -ne '' -and -not $seenSec.ContainsKey($s)) { $seenSec[$s] = $true; [void]$secOrder.Add($s) }
}
foreach ($sid in $defaultSecOrder) {
    if (-not $seenSec.ContainsKey($sid)) { $seenSec[$sid] = $true; [void]$secOrder.Add($sid) }
}

foreach ($tab in $tabs) {
    $server = $tab.server
    $todayKey = Get-ServerDayKey $server $script:NowTs
    $todayStr = Format-DayKey $todayKey $dateFormat
    $srvRec = $servers[$server]
    $srvAccts = Get-Val $srvRec 'accounts' (New-Object System.Collections.Hashtable)

    $charEntries = New-Object System.Collections.Generic.List[object]
    foreach ($acctKey in $tab.accounts) {
        $acctRec = Get-Val $srvAccts $acctKey $null
        if (-not (Is-Table $acctRec)) { continue }
        $charsMap = Get-Val $acctRec 'characters' $null
        $orderedIds = Get-OrderedCharIds $acctRec
        $firstCharId = if ($orderedIds.Count -gt 0) { $orderedIds[0] } else { '' }
        $hasJewelry = (Get-Bool $acctRec 'hasSummersetAccess' $true)
        $totUnlocked = Get-Bool $acctRec 'talesOfTributeUnlocked' $false
        if (-not $totUnlocked -and (Is-Table $charsMap)) {
            foreach ($otherC in $charsMap.Values) {
                if (Get-Bool (Get-Val $otherC 'unlocks' $null) 'talesOfTribute' $false) { $totUnlocked = $true; break }
            }
        }
        $acctDisp = Get-Str $acctRec 'displayName' (Get-Str $acctRec 'account' $acctKey)
        foreach ($cid in $orderedIds) {
            if (Is-CharColHidden $server $acctKey $cid) { continue }
            $cRec = Get-Val $charsMap $cid $null
            if (-not (Is-Table $cRec)) { continue }
            $cName = Get-Str $cRec 'name' $cid
            $isFirstPA = (-not $tab.isVanity) -and ($tab.tier -eq 'primary' -or $tab.tier -eq 'alternate') -and ($cid -eq $firstCharId)
            [void]$charEntries.Add([PSCustomObject]@{
                charId              = $cid
                name                = $cName
                colHeader           = $(if ($tab.isVanity) { "{0}`n({1})" -f $cName, $acctDisp.TrimStart('@') } else { $cName })
                acctKey             = $acctKey
                acctDisp            = $acctDisp
                acctRec             = $acctRec
                rec                 = $cRec
                hasJewelry          = $hasJewelry
                totUnlocked         = $totUnlocked
                isFirstPrimaryOrAlt = $isFirstPA
            })
        }
    }
    $charArr = $charEntries.ToArray()
    if ($charArr.Count -eq 0) { continue }

    $sectionsById = @{}

    function Build-EvalRow {
        param([string]$Id, [string]$Label, [scriptblock]$EvalFn, [bool]$AutoHideIfAllMax = $false, [bool]$AutoHideIfAllDone = $false, [bool]$IsAccountRow = $false)
        if (Is-RowHidden $Id) { return $null }
        $cells = New-Object System.Collections.Generic.List[object]
        $allMax = $true
        $anyDone = $false; $anyEligNotDone = $false
        for ($i = 0; $i -lt $charArr.Count; $i++) {
            $cell = & $EvalFn $charArr[$i] $i
            [void]$cells.Add($cell)
            if (-not $cell.isMaxed) { $allMax = $false }
            if ($cell.isDoneToday) { $anyDone = $true }
            elseif (-not $cell.isUnavailable -and $cell.bg -ne $script:Palette.NA) { $anyEligNotDone = $true }
        }
        if ($AutoHideIfAllMax -and (-not $showAllRows) -and (-not $showMaxedSkillRows) -and (-not (Is-RowPinned $Id)) -and $allMax) {
            return $null
        }
        if ($AutoHideIfAllDone -and (-not $showAllRows) -and (-not (Is-RowPinned $Id)) -and $anyDone -and (-not $anyEligNotDone)) {
            return $null
        }
        return [PSCustomObject]@{ id = $Id; label = $Label; cells = $cells.ToArray(); isAccountRow = $IsAccountRow }
    }

    # 1. CRAFTING & RIDING
    $craftRows = New-Object System.Collections.Generic.List[object]
    foreach ($r in @(
        (Build-EvalRow 'crafting' 'Crafting' { param($ch, $i) Eval-Crafting $ch.rec $todayKey $ch.hasJewelry $todayStr }),
        (Build-EvalRow 'craft_leveled' 'Leveled' { param($ch, $i) Eval-CraftingLeveled $ch.rec $todayKey $ch.hasJewelry } -AutoHideIfAllMax $true),
        (Build-EvalRow 'trait_research' 'Trait Research' { param($ch, $i) Eval-TraitResearch $ch.rec $todayKey $script:NowTs $ch.hasJewelry $ch.isFirstPrimaryOrAlt } -AutoHideIfAllMax $true),
        (Build-EvalRow 'research_scroll' 'Research Scroll' { param($ch, $i) Eval-ResearchScroll $ch.rec $todayKey $script:NowTs $ch.hasJewelry $ch.isFirstPrimaryOrAlt } -AutoHideIfAllMax $true),
        (Build-EvalRow 'riding' 'Riding' { param($ch, $i) Eval-Riding $ch.rec $todayKey $script:NowTs $todayStr } -AutoHideIfAllMax $true)
    )) { if ($null -ne $r) { [void]$craftRows.Add($r) } }
    if ($craftRows.Count -gt 0) { $sectionsById['_sec_crafting'] = [PSCustomObject]@{ id = '_sec_crafting'; label = 'CRAFTING & RIDING'; rows = $craftRows.ToArray() } }

    # 2. DAILY ACTIVITIES
    $dgRow = Build-EvalRow 'dragonguard' 'Dragonguard' { param($ch, $i) Eval-StandardDailyTask $ch.rec (Get-Val (Get-Val $ch.rec 'tasks' $null) 'dragonguard' $null) 'dragonguard' $todayKey @{ title = 'Dragonguard Sanctum Dailies'; unlockKey = 'dragonguard' } $todayStr }
    $hideDgChestAllNA = $false
    if (-not $showAllRows -and -not (Is-RowPinned 'dragonguard_chest') -and $null -ne $dgRow) {
        $allDgNA = $true
        for ($i = 0; $i -lt $charArr.Count; $i++) {
            $cCell = $dgRow.cells[$i]
            $isNA = ($cCell.bg -eq $script:Palette.NA -or $cCell.text -eq 'N/A')
            $hasUnlock = Get-Bool (Get-Val $charArr[$i].rec 'unlocks' $null) 'dragonguardChest' $false
            if (-not $isNA -or $hasUnlock) { $allDgNA = $false; break }
        }
        $hideDgChestAllNA = $allDgNA
    }

    $dailyRows = New-Object System.Collections.Generic.List[object]
    $dailyCandidates = @(
        (Build-EvalRow 'shadowy_supplier' 'Shadowy Supplier' { param($ch, $i) Eval-StandardDailyTask $ch.rec (Get-Val (Get-Val $ch.rec 'tasks' $null) 'shadowy_supplier' $null) 'shadowy_supplier' $todayKey @{ title = 'Shadowy Supplier (Remains-Silent)'; unlockKey = 'shadowySupplier' } $todayStr }),
        $dgRow
    )
    if (-not $hideDgChestAllNA) {
        $dailyCandidates += (Build-EvalRow 'dragonguard_chest' 'Dragonguard Chest' { param($ch, $i) Eval-DragonguardChest $ch.rec $ch.acctRec $todayKey $todayStr } -AutoHideIfAllDone $true)
    }
    $dailyCandidates += @(
        (Build-EvalRow 'tales_of_tribute' 'Tales of Tribute' { param($ch, $i) Eval-StandardDailyTask $ch.rec (Get-Val (Get-Val $ch.rec 'tasks' $null) 'tales_of_tribute' $null) 'tales_of_tribute' $todayKey @{ title = 'Tales of Tribute Daily'; unlockKey = 'talesOfTribute'; isUnlocked = $ch.totUnlocked } $todayStr }),
        (Build-EvalRow 'undaunted_maj' 'Undaunted: Maj' { param($ch, $i) Eval-StandardDailyTask $ch.rec (Get-Val (Get-Val $ch.rec 'tasks' $null) 'undaunted_maj' $null) 'undaunted_maj' $todayKey @{ title = 'Undaunted Pledge: Maj al-Ragath'; minLevel = 45 } $todayStr }),
        (Build-EvalRow 'undaunted_glirion' 'Undaunted: Glirion' { param($ch, $i) Eval-StandardDailyTask $ch.rec (Get-Val (Get-Val $ch.rec 'tasks' $null) 'undaunted_glirion' $null) 'undaunted_glirion' $todayKey @{ title = 'Undaunted Pledge: Glirion'; minLevel = 45 } $todayStr }),
        (Build-EvalRow 'undaunted_urgarlag' 'Undaunted: Urgarlag' { param($ch, $i) Eval-StandardDailyTask $ch.rec (Get-Val (Get-Val $ch.rec 'tasks' $null) 'undaunted_urgarlag' $null) 'undaunted_urgarlag' $todayKey @{ title = 'Undaunted Pledge: Urgarlag'; minLevel = 45 } $todayStr }),
        (Build-EvalRow 'infinite_archive' 'Infinite Archive' { param($ch, $i) Eval-StandardDailyTask $ch.rec (Get-Val (Get-Val $ch.rec 'tasks' $null) 'infinite_archive' $null) 'infinite_archive' $todayKey @{ title = 'Infinite Archive Daily' } $todayStr }),
        (Build-EvalRow 'random_dungeon' 'Random Dungeon' { param($ch, $i) Eval-LFG $ch.rec 'dungeon' 'random_dungeon' 'Random Daily Dungeon' $todayKey $todayStr }),
        (Build-EvalRow 'battleground' 'Battleground' { param($ch, $i) Eval-LFG $ch.rec 'bg' 'battleground' 'Random Daily Battleground' $todayKey $todayStr })
    )
    foreach ($r in $dailyCandidates) { if ($null -ne $r) { [void]$dailyRows.Add($r) } }
    if ($dailyRows.Count -gt 0) { $sectionsById['_sec_daily'] = [PSCustomObject]@{ id = '_sec_daily'; label = 'DAILY ACTIVITIES'; rows = $dailyRows.ToArray() } }

    # 3 & 4. DYNAMIC EVENT & ZONE DAILIES
    foreach ($dynSpec in @(
        @{ prefix = 'evt_';  field = 'eventDailies'; secId = '_sec_events'; secLabel = 'EVENT DAILIES'; checkSeasonal = $true },
        @{ prefix = 'zone_'; field = 'zoneDailies';  secId = '_sec_zones';  secLabel = 'ZONE DAILIES';  checkSeasonal = $false }
    )) {
        $catalog = @{}
        $activeFestivalGroups = @{}
        foreach ($ch in $charArr) {
            $map = Get-Val $ch.rec $dynSpec.field $null
            if (-not (Is-Table $map)) { continue }
            foreach ($kObj in $map.Keys) {
                $k = [string]$kObj
                $rec = $map[$kObj]
                if (-not (Is-Table $rec)) { continue }
                if (-not $catalog.ContainsKey($k)) {
                    $catalog[$k] = [PSCustomObject]@{ id = $k; label = (Get-Str $rec 'label' $k); byChar = @{}; recentlyActive = $false }
                }
                $catalog[$k].byChar[$ch.charId] = $rec
                if ($dynSpec.checkSeasonal -and (Is-EventRecRecentlyActive $rec $todayKey)) {
                    $catalog[$k].recentlyActive = $true
                    $activeFestivalGroups[(Get-SeasonalFestivalGroup $k)] = $true
                }
            }
        }
        # Seed pinned rows for this prefix
        if (Is-Table $pinnedRows) {
            foreach ($pkObj in $pinnedRows.Keys) {
                $pk = [string]$pkObj
                if ($pinnedRows[$pkObj] -eq $true -and $pk.StartsWith($dynSpec.prefix) -and -not $catalog.ContainsKey($pk)) {
                    $lbl = Get-Str $pinnedRowLabels $pk $pk
                    if ($lbl -eq $pk -and $dynSpec.checkSeasonal) {
                        foreach ($ce in $script:CanonicalEventRows) { if ($ce.id -eq $pk) { $lbl = $ce.label; break } }
                    }
                    $catalog[$pk] = [PSCustomObject]@{ id = $pk; label = $lbl; byChar = @{}; recentlyActive = $false }
                }
            }
        }
        # Server-wide scan for seasonal event recent activity (matches RowBuilder.lua)
        if ($dynSpec.checkSeasonal) {
            foreach ($otherAcct in $srvAccts.Values) {
                $otherChars = Get-Val $otherAcct 'characters' $null
                if (-not (Is-Table $otherChars)) { continue }
                foreach ($otherCh in $otherChars.Values) {
                    $omap = Get-Val $otherCh $dynSpec.field $null
                    if (-not (Is-Table $omap)) { continue }
                    foreach ($okObj in $omap.Keys) {
                        $ok = [string]$okObj
                        if (Is-EventRecRecentlyActive $omap[$okObj] $todayKey) {
                            if ($catalog.ContainsKey($ok)) { $catalog[$ok].recentlyActive = $true }
                            $activeFestivalGroups[(Get-SeasonalFestivalGroup $ok)] = $true
                        }
                    }
                }
            }
            if ($showAllRows) {
                foreach ($ce in $script:CanonicalEventRows) {
                    if (-not $catalog.ContainsKey($ce.id)) {
                        $catalog[$ce.id] = [PSCustomObject]@{ id = $ce.id; label = $ce.label; byChar = @{}; recentlyActive = $false; activeFestival = $false }
                    }
                }
            }
            foreach ($ce in $script:CanonicalEventRows) {
                if ($activeFestivalGroups.ContainsKey((Get-SeasonalFestivalGroup $ce.id))) {
                    if (-not $catalog.ContainsKey($ce.id)) {
                        $catalog[$ce.id] = [PSCustomObject]@{ id = $ce.id; label = $ce.label; byChar = @{}; recentlyActive = $true; activeFestival = $true }
                    } else {
                        Add-Member -InputObject $catalog[$ce.id] -NotePropertyName 'activeFestival' -NotePropertyValue $true -Force
                    }
                }
            }
        }

        $visEntries = @($catalog.Values | Where-Object {
            $isActFest = $dynSpec.checkSeasonal -and ($_.PSObject.Properties['activeFestival'] -and $_.activeFestival -eq $true)
            $showAllRows -or (($isActFest -or (Should-ShowDynamicRow $_.byChar $charArr $todayKey $_.id)) -and -not (Is-RowHidden $_.id))
        } | Sort-Object label, id)

        $dynRows = New-Object System.Collections.Generic.List[object]
        foreach ($ent in $visEntries) {
            $isAvail = (-not $dynSpec.checkSeasonal) -or (-not (Is-SeasonalHolidayEvent $ent.id)) -or $ent.recentlyActive -or $activeFestivalGroups.ContainsKey((Get-SeasonalFestivalGroup $ent.id))
            $evalOpts = if ($dynSpec.checkSeasonal) { @{ title = $ent.label; isAvailable = $isAvail } } else { @{ title = $ent.label } }
            $eid = $ent.id; $efield = $dynSpec.field
            $r = Build-EvalRow $eid $ent.label { param($ch, $i) Eval-StandardDailyTask $ch.rec (Get-Val (Get-Val $ch.rec $efield $null) $eid $null) $eid $todayKey $evalOpts $todayStr }
            if ($null -ne $r) { [void]$dynRows.Add($r) }
        }
        if ($dynRows.Count -gt 0) { $sectionsById[$dynSpec.secId] = [PSCustomObject]@{ id = $dynSpec.secId; label = $dynSpec.secLabel; rows = $dynRows.ToArray() } }
    }

    # 5. SKILLS & MASTERY
    $skillRows = New-Object System.Collections.Generic.List[object]
    foreach ($r in @(
        (Build-EvalRow 'char_level' 'Character Level' { param($ch, $i) Eval-CharacterLevel $ch.rec $todayKey } -AutoHideIfAllMax $true),
        (Build-EvalRow 'companions' 'Companions' { param($ch, $i) Eval-Companions $ch.rec $todayKey } -AutoHideIfAllMax $true),
        (Build-EvalRow 'skill_class' 'Class Skills' { param($ch, $i) Eval-ClassSkills $ch.rec $todayKey } -AutoHideIfAllMax $true),
        (Build-EvalRow 'skill_antiquities' 'Excavation/Scrying' { param($ch, $i) Eval-DualSkillLine $ch.rec 'excavation' 'E' 'scrying' 'S' 'skill_antiquities' 'Excavation / Scrying' $todayKey } -AutoHideIfAllMax $true),
        (Build-EvalRow 'skill_legerdemain' 'Legerdemain' { param($ch, $i) Eval-Legerdemain $ch.rec $todayKey $todayStr } -AutoHideIfAllMax $true),
        (Build-EvalRow 'skill_db' 'Dark Brotherhood' { param($ch, $i) Eval-SkillWithOptionalDaily $ch.rec 'dark_brotherhood' 'db_daily' 'skill_db' 'Dark Brotherhood' $todayKey $todayStr } -AutoHideIfAllMax $true),
        (Build-EvalRow 'skill_ava' 'Alliance War' { param($ch, $i) Eval-DualSkillLine $ch.rec 'assault' 'A' 'support' 'S' 'skill_ava' 'Alliance War (Assault / Support)' $todayKey } -AutoHideIfAllMax $true),
        (Build-EvalRow 'skill_fighters' 'Fighters' { param($ch, $i) Eval-SkillWithOptionalDaily $ch.rec 'fighters' 'fighters_daily' 'skill_fighters' 'Fighters Guild' $todayKey $todayStr } -AutoHideIfAllMax $true),
        (Build-EvalRow 'skill_mages' 'Mages' { param($ch, $i) Eval-SkillWithOptionalDaily $ch.rec 'mages' 'mages_daily' 'skill_mages' 'Mages Guild' $todayKey $todayStr } -AutoHideIfAllMax $true),
        (Build-EvalRow 'skill_psijic' 'Psijic' { param($ch, $i) Eval-SkillWithOptionalDaily $ch.rec 'psijic' '' 'skill_psijic' 'Psijic Order' $todayKey $todayStr } -AutoHideIfAllMax $true),
        (Build-EvalRow 'skill_thieves' 'Thieves' { param($ch, $i) Eval-SkillWithOptionalDaily $ch.rec 'thieves' 'thieves_daily' 'skill_thieves' 'Thieves Guild' $todayKey $todayStr } -AutoHideIfAllMax $true),
        (Build-EvalRow 'skill_undaunted_delve' 'Undaunted (Delve)' { param($ch, $i) Eval-SkillWithOptionalDaily $ch.rec 'undaunted' 'undaunted_delve' 'skill_undaunted_delve' 'Undaunted (Bolgrul Delve)' $todayKey $todayStr } -AutoHideIfAllMax $true)
    )) { if ($null -ne $r) { [void]$skillRows.Add($r) } }
    if ($skillRows.Count -gt 0) { $sectionsById['_sec_skills'] = [PSCustomObject]@{ id = '_sec_skills'; label = 'SKILLS & MASTERY'; rows = $skillRows.ToArray() } }

    # 6. ACCOUNT SECTION
    $acctRows = New-Object System.Collections.Generic.List[object]
    $isVanityTab = $tab.isVanity
    foreach ($r in @(
        (Build-EvalRow 'acct_daily_login' 'Daily Login' { param($ch, $i) if (-not $isVanityTab -and $i -gt 0) { $b = New-Cell; $b.isBlank = $true; return $b } else { return (Eval-AccountLogin $ch.acctRec $todayKey $todayStr) } } -IsAccountRow $true),
        (Build-EvalRow 'acct_clear_email' 'Clear Email' { param($ch, $i) if (-not $isVanityTab -and $i -gt 0) { $b = New-Cell; $b.isBlank = $true; return $b } else { return (Eval-AccountMail $ch.acctRec $script:NowTs) } } -IsAccountRow $true),
        (Build-EvalRow 'acct_companion_buffs' 'Comp Buffs' { param($ch, $i) if (-not $isVanityTab -and $i -gt 0) { $b = New-Cell; $b.isBlank = $true; return $b } else { return (Eval-AccountCompanionBuffs $ch.acctRec) } } -IsAccountRow $true),
        (Build-EvalRow 'acct_set_stations' 'Set Stations' { param($ch, $i) if (-not $isVanityTab -and $i -gt 0) { $b = New-Cell; $b.isBlank = $true; return $b } else { return (Eval-AccountSetStations $ch.acctRec) } } -IsAccountRow $true)
    )) { if ($null -ne $r) { [void]$acctRows.Add($r) } }
    if ($acctRows.Count -gt 0) { $sectionsById['_sec_account'] = [PSCustomObject]@{ id = '_sec_account'; label = 'ACCOUNT'; rows = $acctRows.ToArray() } }

    # Assemble ordered sections + TO DO rows
    $orderedSections = New-Object System.Collections.Generic.List[object]
    $todoRows = New-Object System.Collections.Generic.List[object]
    foreach ($sid in $secOrder) {
        if ($sectionsById.ContainsKey($sid)) {
            $sec = $sectionsById[$sid]
            [void]$orderedSections.Add($sec)
            if ($sid -ne '_sec_account') {
                foreach ($row in $sec.rows) {
                    if (Is-TodoRowHidden $row.id) { continue }
                    $hasTodo = $false
                    foreach ($c in $row.cells) {
                        if ($c.isReadyTurnIn -or $c.isDoThisActive) { $hasTodo = $true; break }
                    }
                    if ($hasTodo) { [void]$todoRows.Add($row) }
                }
            }
        }
    }

    [void]$evaluatedTabs.Add([PSCustomObject]@{
        id       = $tab.id
        label    = $tab.label
        server   = $server
        tier     = $tab.tier
        isVanity = $tab.isVanity
        todayStr = $todayStr
        chars    = $charArr
        sections = $orderedSections.ToArray()
        todoRows = $todoRows.ToArray()
    })
}

$alerts = Get-AllAccountAlerts

# ------------------------------------------------------------------------------
# Render Self-Contained Dark-Theme HTML Dashboard
# ------------------------------------------------------------------------------

function Html-Esc {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return [System.Net.WebUtility]::HtmlEncode($Text)
}

function Render-CellHtml {
    param($Cell)
    if ($Cell.isBlank) {
        return '<td class="cell blank"></td>'
    }
    $tipAttr = if (-not [string]::IsNullOrEmpty($Cell.tooltip)) { ' title="' + (Html-Esc $Cell.tooltip) + '"' } else { '' }
    if ($null -ne $Cell.segments -and $Cell.segments.Count -gt 0) {
        $segSb = New-Object System.Text.StringBuilder
        $extraClass = if ($Cell.isDoThisActive) { ' do-this-ring' } else { '' }
        [void]$segSb.Append('<td class="cell seg-cell' + $extraClass + '" style="background:' + $Cell.bg + ';"' + $tipAttr + '><div class="seg-wrap">')
        foreach ($seg in $Cell.segments) {
            [void]$segSb.Append('<span class="seg" style="background:' + $seg.bg + ';color:' + $seg.fg + ';">' + (Html-Esc $seg.text) + '</span>')
        }
        [void]$segSb.Append('</div></td>')
        return $segSb.ToString()
    }
    return '<td class="cell" style="background:' + $Cell.bg + ';color:' + $Cell.fg + ';"' + $tipAttr + '>' + (Html-Esc $Cell.text) + '</td>'
}

function Render-GridTableHtml {
    param([object[]]$Chars, [object[]]$Rows, [bool]$IsVanity, [bool]$TodoHighlightOnly = $false)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<div class="table-wrap"><table class="dt-table"><thead><tr><th class="row-hdr">Activity</th>')
    foreach ($ch in $Chars) {
        if ($IsVanity) {
            [void]$sb.Append('<th class="col-hdr">' + (Html-Esc $ch.name) + '<div class="sub-acct">' + (Html-Esc $ch.acctDisp.TrimStart('@')) + '</div></th>')
        } else {
            [void]$sb.Append('<th class="col-hdr">' + (Html-Esc $ch.name) + '</th>')
        }
    }
    [void]$sb.Append('</tr></thead><tbody>')
    foreach ($row in $Rows) {
        [void]$sb.Append('<tr><td class="row-lbl">' + (Html-Esc $row.label) + '</td>')
        foreach ($cell in $row.cells) {
            if ($TodoHighlightOnly -and (-not $cell.isReadyTurnIn) -and (-not $cell.isDoThisActive)) {
                $dimCell = [PSCustomObject]@{
                    text = $cell.text; bg = $cell.bg; fg = $cell.fg; tooltip = $cell.tooltip
                    segments = $cell.segments; isBlank = $cell.isBlank; isDoThisActive = $false
                }
                $rendered = Render-CellHtml $dimCell
                [void]$sb.Append($rendered.Replace('class="cell', 'class="cell muted'))
            } else {
                [void]$sb.Append((Render-CellHtml $cell))
            }
        }
        [void]$sb.Append('</tr>')
    }
    [void]$sb.Append('</tbody></table></div>')
    return $sb.ToString()
}

$naResetSecs = Get-SecondsUntilNextReset 'NA' $script:NowTs
$euResetSecs = Get-SecondsUntilNextReset 'EU' $script:NowTs
$naResetTargetMs = ($script:NowTs + $naResetSecs) * 1000
$euResetTargetMs = ($script:NowTs + $euResetSecs) * 1000
$totalTodoRows = 0
foreach ($et in $evaluatedTabs) { $totalTodoRows += $et.todoRows.Count }

$html = New-Object System.Text.StringBuilder
[void]$html.Append(@"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>DailyTracker — Offline TO DO &amp; Dashboard</title>
<style>
  :root {
    --bg: #12141a;
    --panel: #1a1d26;
    --border: #2c3140;
    --text: #e8ebf0;
    --muted: #9aa0ae;
    --accent: #e8d49e;
  }
  * { box-sizing: border-box; }
  body {
    margin: 0; padding: 16px 20px 36px;
    background: var(--bg); color: var(--text);
    font-family: "Segoe UI", -apple-system, BlinkMacSystemFont, Roboto, sans-serif;
    font-size: 13px; line-height: 1.35;
  }
  .topbar {
    display: flex; flex-wrap: wrap; align-items: baseline; justify-content: space-between;
    gap: 10px 20px; padding: 12px 16px; background: var(--panel);
    border: 1px solid var(--border); border-radius: 8px; margin-bottom: 12px;
  }
  .brand { font-size: 18px; font-weight: 700; color: var(--accent); letter-spacing: 0.3px; }
  .meta { display: flex; flex-wrap: wrap; gap: 8px 18px; color: var(--muted); font-size: 12px; }
  .meta strong { color: var(--text); font-weight: 600; }
  .alerts-bar {
    display: flex; flex-wrap: wrap; align-items: center; gap: 6px 8px;
    padding: 9px 14px; background: #181a22; border: 1px solid var(--border);
    border-radius: 8px; margin-bottom: 12px;
  }
  .alerts-title { font-weight: 700; color: var(--accent); margin-right: 6px; font-size: 12px; text-transform: uppercase; letter-spacing: 0.5px; }
  .alert-pill { padding: 3px 8px; border-radius: 4px; font-weight: 600; font-size: 12px; }
  .alert-crit { background: rgba(189, 36, 36, 0.30); color: #ff7b7b; border: 1px solid rgba(255, 85, 85, 0.45); }
  .alert-warn { background: rgba(189, 158, 26, 0.25); color: #ffdf66; border: 1px solid rgba(238, 208, 68, 0.40); }
  .alert-login { background: rgba(56, 97, 122, 0.35); color: #99ccff; border: 1px solid rgba(136, 204, 255, 0.35); }
  .alert-ok { color: #66dd88; font-weight: 600; }
  .tabs {
    display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 14px;
    border-bottom: 1px solid var(--border); padding-bottom: 8px;
  }
  .tab-btn {
    background: var(--panel); color: var(--text); border: 1px solid var(--border);
    border-radius: 6px; padding: 6px 12px; cursor: pointer; font-size: 12.5px; font-weight: 600;
    transition: background 0.12s, border-color 0.12s;
  }
  .tab-btn:hover { background: #242938; border-color: #4a536b; }
  .tab-btn.active { background: #2a344a; border-color: #7ea8e0; color: #ffffff; }
  .badge {
    display: inline-block; margin-left: 5px; padding: 1px 6px; border-radius: 10px;
    background: #ad474d; color: #fff; font-size: 11px; font-weight: 700;
  }
  .badge-zero { background: #2c3140; color: var(--muted); }
  .tab-pane { display: none; }
  .tab-pane.active { display: block; }
  .card {
    background: var(--panel); border: 1px solid var(--border); border-radius: 8px;
    margin-bottom: 14px; overflow: hidden;
  }
  .card-hdr {
    display: flex; align-items: center; justify-content: space-between;
    padding: 8px 14px; background: #1f2534; border-bottom: 1px solid var(--border);
    font-weight: 700; color: var(--accent);
  }
  .card-hdr button {
    background: #2b354b; color: #dce7ff; border: 1px solid #445373; border-radius: 4px;
    padding: 3px 9px; font-size: 11.5px; cursor: pointer;
  }
  .card-hdr button:hover { background: #364360; }
  details.sec {
    background: var(--panel); border: 1px solid var(--border); border-radius: 8px;
    margin-bottom: 10px; overflow: hidden;
  }
  details.sec > summary {
    cursor: pointer; list-style: none; padding: 7px 14px; font-weight: 700;
    background: #1a2438; color: #c8daf8; letter-spacing: 0.4px; font-size: 12px;
    user-select: none; border-bottom: 1px solid transparent;
  }
  details.sec[open] > summary { border-bottom-color: var(--border); }
  details.sec > summary::before { content: "[+] "; color: var(--muted); }
  details.sec[open] > summary::before { content: "[-] "; color: var(--accent); }
  details.sec.todo-sec > summary { background: #3a1f26; color: #ffcccc; }
  .table-wrap { overflow-x: auto; }
  table.dt-table { border-collapse: collapse; width: max-content; min-width: 100%; }
  .dt-table th, .dt-table td {
    border: 1px solid #1f232e; padding: 4px 6px; text-align: center; white-space: nowrap;
  }
  .dt-table th.row-hdr, .dt-table td.row-lbl {
    position: sticky; left: 0; z-index: 2; text-align: left;
    background: #171a22; min-width: 155px; max-width: 210px; font-weight: 600;
    padding: 4px 10px; overflow: hidden; text-overflow: ellipsis;
  }
  .dt-table th.col-hdr {
    background: #1d212c; color: #d8dee9; min-width: 82px; font-size: 12px; padding: 5px 6px;
  }
  .sub-acct { font-size: 10.5px; color: var(--muted); font-weight: 400; }
  .dt-table td.cell { min-width: 82px; font-size: 12px; font-weight: 600; }
  .dt-table td.cell.blank { background: #161820; border-color: #1c1f29; }
  .dt-table td.cell.muted { opacity: 0.42; }
  .dt-table td.seg-cell { padding: 2px; }
  .dt-table td.do-this-ring { box-shadow: inset 0 0 0 2px #ad474d; }
  .seg-wrap { display: flex; gap: 1px; justify-content: stretch; width: 100%; }
  .seg {
    flex: 1 1 0; min-width: 13px; height: 20px; line-height: 20px;
    font-size: 11px; font-weight: 700; text-align: center; border-radius: 2px;
  }
  .empty-note { padding: 14px 16px; color: var(--muted); }
  .clean-accts { padding: 10px 14px; color: var(--muted); font-size: 12px; }
  .legend {
    margin-top: 16px; padding: 10px 14px; background: var(--panel);
    border: 1px solid var(--border); border-radius: 8px;
    display: flex; flex-wrap: wrap; gap: 6px 12px; font-size: 11.5px; color: var(--muted);
  }
  .leg-item { display: inline-flex; align-items: center; gap: 5px; }
  .leg-swatch { display: inline-block; width: 12px; height: 12px; border-radius: 2px; }
</style>
</head>
<body>
"@)

# Header bar
[void]$html.Append('<div class="topbar">')
[void]$html.Append('<div class="brand">DailyTracker — Offline TO DO &amp; Dashboard</div>')
[void]$html.Append('<div class="meta">')
[void]$html.Append('<span>Generated: <strong>' + (Html-Esc $script:NowLocal.ToString('yyyy-MM-dd HH:mm:ss')) + '</strong></span>')
[void]$html.Append('<span>SavedVars: <strong>' + (Html-Esc $svInfo.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')) + '</strong></span>')
[void]$html.Append('<span>NA Reset: <strong id="na-cd">' + (Html-Esc (Format-DetailedCountdown $naResetSecs)) + '</strong></span>')
[void]$html.Append('<span>EU Reset: <strong id="eu-cd">' + (Html-Esc (Format-DetailedCountdown $euResetSecs)) + '</strong></span>')
[void]$html.Append('</div></div>')

# Alerts bar
[void]$html.Append('<div class="alerts-bar"><span class="alerts-title">Alerts</span>')
if ($alerts.Count -eq 0) {
    [void]$html.Append('<span class="alert-ok">No account mail or login alerts.</span>')
} else {
    foreach ($al in $alerts) {
        $cls = if ($al.kind -eq 'crit') { 'alert-crit' } elseif ($al.kind -eq 'warn') { 'alert-warn' } else { 'alert-login' }
        [void]$html.Append('<span class="alert-pill ' + $cls + '">' + (Html-Esc $al.text) + '</span>')
    }
}
[void]$html.Append('</div>')

# Tab buttons
[void]$html.Append('<div class="tabs">')
$todoBadgeCls = if ($totalTodoRows -gt 0) { 'badge' } else { 'badge badge-zero' }
[void]$html.Append('<button type="button" class="tab-btn active" data-tab="overview">All Accounts TO DO<span class="' + $todoBadgeCls + '">' + $totalTodoRows + '</span></button>')
for ($ti = 0; $ti -lt $evaluatedTabs.Count; $ti++) {
    $et = $evaluatedTabs[$ti]
    $cnt = $et.todoRows.Count
    $bHtml = if ($cnt -gt 0) { '<span class="badge">' + $cnt + '</span>' } else { '' }
    [void]$html.Append('<button type="button" class="tab-btn" data-tab="tab-' + $ti + '">' + (Html-Esc $et.label) + $bHtml + '</button>')
}
[void]$html.Append('</div>')

# Default "All Accounts TO DO" Overview Tab
[void]$html.Append('<div class="tab-pane active" id="pane-overview">')
$cleanTabs = New-Object System.Collections.Generic.List[string]
$anyTodoOverview = $false
for ($ti = 0; $ti -lt $evaluatedTabs.Count; $ti++) {
    $et = $evaluatedTabs[$ti]
    if ($et.todoRows.Count -gt 0) {
        $anyTodoOverview = $true
        [void]$html.Append('<div class="card"><div class="card-hdr"><span>' + (Html-Esc $et.label) + ' — TO DO (' + $et.todoRows.Count + ')</span><button type="button" data-jump="tab-' + $ti + '">Open Full Tab</button></div>')
        [void]$html.Append((Render-GridTableHtml $et.chars $et.todoRows $et.isVanity $true))
        [void]$html.Append('</div>')
    } else {
        [void]$cleanTabs.Add($et.label)
    }
}
if (-not $anyTodoOverview) {
    [void]$html.Append('<div class="card"><div class="empty-note">All clear — no active TURN IN quests or DO THIS flags across any account! Switch to an account tab above to inspect full daily grids.</div></div>')
}
if ($cleanTabs.Count -gt 0) {
    [void]$html.Append('<div class="card"><div class="clean-accts"><strong>No active TO DO items:</strong> ' + (Html-Esc ($cleanTabs -join ', ')) + '</div></div>')
}
[void]$html.Append('</div>')

# Per-account / Vanity tabs
for ($ti = 0; $ti -lt $evaluatedTabs.Count; $ti++) {
    $et = $evaluatedTabs[$ti]
    [void]$html.Append('<div class="tab-pane" id="pane-tab-' + $ti + '">')
    if ($et.todoRows.Count -gt 0) {
        [void]$html.Append('<details class="sec todo-sec" open><summary>TO DO (' + $et.todoRows.Count + ')</summary>')
        [void]$html.Append((Render-GridTableHtml $et.chars $et.todoRows $et.isVanity $true))
        [void]$html.Append('</details>')
    }
    foreach ($sec in $et.sections) {
        [void]$html.Append('<details class="sec" open><summary>' + (Html-Esc $sec.label) + ' (' + $sec.rows.Count + ')</summary>')
        [void]$html.Append((Render-GridTableHtml $et.chars $sec.rows $et.isVanity $false))
        [void]$html.Append('</details>')
    }
    [void]$html.Append('</div>')
}

# Color Legend
[void]$html.Append(@"
<div class="legend">
  <span class="leg-item"><span class="leg-swatch" style="background:#1F8529"></span>DONE</span>
  <span class="leg-item"><span class="leg-swatch" style="background:#CC5C12"></span>TURN IN</span>
  <span class="leg-item"><span class="leg-swatch" style="background:#B8941F"></span>Started Today / Open Slot</span>
  <span class="leg-item"><span class="leg-swatch" style="background:#8F577A"></span>Started Earlier</span>
  <span class="leg-item"><span class="leg-swatch" style="background:#1A8A9E"></span>MAX</span>
  <span class="leg-item"><span class="leg-swatch" style="background:#38617A"></span>ENOUGH (only optional traits remain)</span>
  <span class="leg-item"><span class="leg-swatch" style="background:#8F248F"></span>LOW LVL</span>
  <span class="leg-item"><span class="leg-swatch" style="background:#AD474D"></span>DO THIS</span>
  <span class="leg-item"><span class="leg-swatch" style="background:#BD2424"></span>Mail &lt;=3d</span>
  <span class="leg-item"><span class="leg-swatch" style="background:#2E3038;border:1px solid #F2EB8C"></span><span style="color:#F2EB8C">AVAIL / READY</span></span>
</div>
<script>
(function() {
  var btns = document.querySelectorAll('.tab-btn');
  var panes = document.querySelectorAll('.tab-pane');
  function selectTab(id) {
    for (var i = 0; i < btns.length; i++) {
      btns[i].classList.toggle('active', btns[i].getAttribute('data-tab') === id);
    }
    for (var j = 0; j < panes.length; j++) {
      panes[j].classList.toggle('active', panes[j].id === 'pane-' + id);
    }
  }
  for (var i = 0; i < btns.length; i++) {
    btns[i].addEventListener('click', function() { selectTab(this.getAttribute('data-tab')); });
  }
  var jumps = document.querySelectorAll('[data-jump]');
  for (var k = 0; k < jumps.length; k++) {
    jumps[k].addEventListener('click', function() { selectTab(this.getAttribute('data-jump')); });
  }
  var naTarget = $naResetTargetMs;
  var euTarget = $euResetTargetMs;
  function fmtCd(ms) {
    var s = Math.max(0, Math.floor((ms - Date.now()) / 1000));
    var h = Math.floor(s / 3600);
    var m = Math.floor((s % 3600) / 60);
    return h > 0 ? (h + 'h ' + (m < 10 ? '0' : '') + m + 'm') : (Math.max(1, m) + 'm');
  }
  function tick() {
    var naEl = document.getElementById('na-cd');
    var euEl = document.getElementById('eu-cd');
    if (naEl) naEl.textContent = fmtCd(naTarget);
    if (euEl) euEl.textContent = fmtCd(euTarget);
  }
  tick();
  setInterval(tick, 30000);
})();
</script>
</body>
</html>
"@)

$outDir = Split-Path -Parent $OutHtml
if (-not [string]::IsNullOrWhiteSpace($outDir) -and -not (Test-Path -LiteralPath $outDir -PathType Container)) {
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
}
[System.IO.File]::WriteAllText($OutHtml, $html.ToString(), (New-Object System.Text.UTF8Encoding($false)))
Write-Host ("Generated DailyTracker offline dashboard ({0} tab(s), {1} TO DO row(s), {2} alert(s)): {3}" -f $evaluatedTabs.Count, $totalTodoRows, $alerts.Count, $OutHtml)

if (-not $NoOpen) {
    Start-Process -FilePath $OutHtml
}
