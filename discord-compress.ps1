# Discord video compressor - drag video files onto the desktop shortcut.
# Re-encodes each video to fit under Discord's free upload limit at the best
# quality that fits, saves "<name>-discord.mp4" next to the original, and puts
# the result on the clipboard so you can Ctrl+V straight into Discord.
#
# Settings you may want to change are the defaults in the param block below.

[CmdletBinding(PositionalBinding = $false)]
param(
    # Discord free upload limit in MiB. 20 since August 2026 (was 10).
    # If Discord rejects the output as too large, set this to 10.
    [double]$LimitMiB = 20,

    # 'av1'  = best quality; plays in-app on Discord desktop, web, iOS, Android.
    # 'h264' = plays on absolutely everything, but looks clearly worse per MB.
    [ValidateSet('av1', 'h264')]
    [string]$Codec = 'av1',

    # Never output more than this many pixels on the short side (1440 = 1440p).
    [int]$MaxShortSide = 1440,

    # AV1 encoder effort: 0 = automatic. Lower is slower and very slightly better.
    # Measured on a 1440p60 game clip at equal size: 3 takes 2.5x the CPU time of 5
    # for +0.6 VMAF, which nobody can see.
    [ValidateRange(0, 10)]
    [int]$Preset = 0,

    # Mix every audio track together (e.g. game + mic) instead of using the first.
    [switch]$MixAllAudio,

    # Don't pause / open Explorer / touch the clipboard at the end (for testing).
    [switch]$Quiet,

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Paths
)

$ErrorActionPreference = 'Stop'
$inv = [System.Globalization.CultureInfo]::InvariantCulture
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $Host.UI.RawUI.WindowTitle = 'Discord video compressor' } catch { }
$env:SVT_LOG = '1'   # keep the AV1 encoder's banner out of the window

function Find-Tool([string]$name) {
    $cmd = Get-Command "$name.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links\$name.exe"),
        (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Packages\Gyan.FFmpeg*\*\bin\$name.exe")
    )
    foreach ($c in $candidates) {
        $hit = Get-Item $c -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    throw "$name.exe was not found. Install it with: winget install Gyan.FFmpeg"
}

function Format-Size([double]$bytes) {
    return ('{0:N2} MB' -f ($bytes / 1MB))
}

function ConvertTo-Number($value) {
    if ($null -eq $value) { return 0.0 }
    $d = 0.0
    if ([double]::TryParse([string]$value, [System.Globalization.NumberStyles]::Float, $inv, [ref]$d)) { return $d }
    return 0.0
}

function Get-VideoInfo([string]$path) {
    $json = & $script:ffprobe -v error -print_format json -show_format -show_streams -i $path
    if ($LASTEXITCODE -ne 0 -or -not $json) { throw 'ffprobe could not read this file (is it a video?).' }
    $info = ($json -join "`n") | ConvertFrom-Json

    $video = $info.streams | Where-Object {
        $_.codec_type -eq 'video' -and -not ($_.disposition -and $_.disposition.attached_pic -eq 1)
    } | Select-Object -First 1
    if (-not $video) { throw 'No video stream found in this file.' }
    $audio = @($info.streams | Where-Object { $_.codec_type -eq 'audio' })

    $duration = ConvertTo-Number $info.format.duration
    if ($duration -le 0) { $duration = ConvertTo-Number $video.duration }
    if ($duration -le 0) { throw 'Could not determine the video duration.' }

    # Frame rate as a rational (e.g. 60000/1001).
    $rate = [string]$video.avg_frame_rate
    if (-not $rate -or $rate -match '^0/|/0$') { $rate = [string]$video.r_frame_rate }
    $num = 30.0; $den = 1.0
    if ($rate -match '^(\d+)/(\d+)$' -and [double]$Matches[2] -gt 0 -and [double]$Matches[1] -gt 0) {
        $num = [double]$Matches[1]; $den = [double]$Matches[2]
    }
    $fps = $num / $den
    if ($fps -gt 1000 -or $fps -lt 1) { $num = 30.0; $den = 1.0; $fps = 30.0 }

    # ffmpeg auto-rotates phone videos, so work in display orientation.
    $rotation = 0.0
    if ($video.tags -and $video.tags.rotate) { $rotation = ConvertTo-Number $video.tags.rotate }
    foreach ($sd in @($video.side_data_list)) {
        if ($sd -and $null -ne $sd.rotation) { $rotation = ConvertTo-Number $sd.rotation }
    }
    $w = [int]$video.width; $h = [int]$video.height
    # Stretched recordings (e.g. 4:3 flagged to display as 16:9): players disagree
    # about that flag, so work in the shape it should be seen in.
    $stretched = $false
    if ([string]$video.sample_aspect_ratio -match '^(\d+):(\d+)$' -and [int]$Matches[1] -gt 0 -and [int]$Matches[2] -gt 0) {
        $sar = [double]$Matches[1] / [double]$Matches[2]
        if ([math]::Abs($sar - 1) -gt 0.01) {
            $stretched = $true
            if ($sar -gt 1) { $w = [int]([math]::Round($w * $sar / 2) * 2) }
            else { $h = [int]([math]::Round($h / $sar / 2) * 2) }
        }
    }
    if (([math]::Abs([math]::Round($rotation)) % 180) -eq 90) { $w, $h = $h, $w }

    $firstAudio = $null
    if ($audio.Count -gt 0) { $firstAudio = $audio[0] }

    return [pscustomobject]@{
        Duration     = $duration
        Width        = $w
        Height       = $h
        FpsNum       = $num
        FpsDen       = $den
        Fps          = $fps
        VideoCodec   = [string]$video.codec_name
        PixFmt       = [string]$video.pix_fmt
        Stretched    = $stretched
        AudioCount   = $audio.Count
        AudioCodec   = $(if ($firstAudio) { [string]$firstAudio.codec_name } else { '' })
        AudioBitrate = $(if ($firstAudio) { ConvertTo-Number $firstAudio.bit_rate } else { 0.0 })
        AudioChans   = $(if ($firstAudio) { [int]$firstAudio.channels } else { 0 })
    }
}

# Choose the resolution + frame rate with the most pixels per second that the
# available video bitrate can still encode cleanly.
# $below: only consider pictures with fewer pixels per second than this.
function Select-Picture($info, [double]$videoKbps, [double]$below = [double]::MaxValue) {
    # Bits per pixel below which a smaller picture is the better choice. Measured on
    # Foxhole and TF2 clips: with AV1 the larger picture still looked better at
    # 0.0085, and just under that the encoder can no longer hit its target size.
    $minBpp = $(if ($Codec -eq 'av1') { 0.010 } else { 0.030 })

    $short = [math]::Min($info.Width, $info.Height)
    $rungs = @([math]::Min($short, $MaxShortSide))
    foreach ($r in 1440, 1080, 900, 720, 540, 480, 360, 240) {
        if ($r -lt $rungs[0]) { $rungs += $r }
    }

    $rates = @()
    if ($info.Fps -gt 60.5) {
        $rates += [pscustomobject]@{ Fps = 60.0; Expr = '60' }
        $rates += [pscustomobject]@{ Fps = 30.0; Expr = '30' }
    } else {
        $rates += [pscustomobject]@{ Fps = $info.Fps; Expr = $null }
        if ($info.Fps -gt 33) {
            $rates += [pscustomobject]@{
                Fps  = $info.Fps / 2
                Expr = ('{0}/{1}' -f [long]$info.FpsNum, [long]($info.FpsDen * 2))
            }
        }
    }

    $options = foreach ($r in $rungs) {
        $scale = $r / $short
        $w = [int]([math]::Round($info.Width * $scale / 2) * 2)
        $h = [int]([math]::Round($info.Height * $scale / 2) * 2)
        if ($scale -eq 1) {
            $w = $info.Width - ($info.Width % 2)
            $h = $info.Height - ($info.Height % 2)
        }
        foreach ($rate in $rates) {
            # Smooth motion matters more than size until the picture is down to 720p.
            if ($rate -ne $rates[0] -and $r -gt 720) { continue }
            [pscustomobject]@{
                Width     = $w
                Height    = $h
                Fps       = $rate.Fps
                FpsExpr   = $rate.Expr
                Resize    = ($info.Stretched -or $w -ne $info.Width -or $h -ne $info.Height)
                PixelRate = [double]$w * $h * $rate.Fps
            }
        }
    }
    $all = @($options | Sort-Object PixelRate -Descending)
    $options = @($all | Where-Object { $_.PixelRate -lt $below })
    if ($options.Count -eq 0) { return $null }

    foreach ($o in $options) {
        if (($videoKbps * 1000 / $o.PixelRate) -ge $minBpp) {
            $o | Add-Member -NotePropertyName Starved -NotePropertyValue $false
            return $o
        }
    }
    $last = $options[-1]
    $last | Add-Member -NotePropertyName Starved -NotePropertyValue $true
    return $last
}

function Select-Audio($info, [double]$totalKbps) {
    if ($info.AudioCount -eq 0) {
        return [pscustomobject]@{ Kbps = 0.0; Args = @('-an'); Label = 'none' }
    }
    $kbps = 48; $chans = 1
    if     ($totalKbps -ge 4000) { $kbps = 192; $chans = 2 }
    elseif ($totalKbps -ge 2000) { $kbps = 160; $chans = 2 }
    elseif ($totalKbps -ge 1000) { $kbps = 128; $chans = 2 }
    elseif ($totalKbps -ge 500)  { $kbps = 96;  $chans = 2 }
    elseif ($totalKbps -ge 250)  { $kbps = 64;  $chans = 2 }
    if ($info.AudioChans -eq 1) { $chans = 1; $kbps = [math]::Min($kbps, 96) }

    $mixing = ($MixAllAudio -and $info.AudioCount -gt 1)

    # Source audio that is already small AAC is passed through untouched.
    $srcKbps = $info.AudioBitrate / 1000
    if (-not $mixing -and $info.AudioCodec -eq 'aac' -and $info.AudioChans -le 2 -and
        $srcKbps -gt 0 -and $srcKbps -le ($kbps * 1.15)) {
        return [pscustomobject]@{
            Kbps  = $srcKbps
            Args  = @('-map', '0:a:0', '-c:a', 'copy')
            Label = ('original AAC, {0:N0} kbps' -f $srcKbps)
        }
    }

    $a = @()
    if ($mixing) {
        $inputs = (0..($info.AudioCount - 1) | ForEach-Object { "[0:a:$_]" }) -join ''
        $a += @('-filter_complex', "${inputs}amix=inputs=$($info.AudioCount):normalize=0[aout]", '-map', '[aout]')
    } else {
        $a += @('-map', '0:a:0')
    }
    $a += @('-c:a', 'aac', '-b:a', "${kbps}k", '-ac', "$chans")
    return [pscustomobject]@{ Kbps = [double]$kbps; Args = $a; Label = "AAC $kbps kbps" }
}

function Get-EncoderArgs($picture, [double]$duration) {
    $work = $picture.PixelRate * $duration   # total pixels to encode
    if ($Codec -eq 'av1') {
        # Slower preset = better quality; step down for long videos so it finishes.
        # (Lower numbers look very slightly better and take much longer.)
        $preset = 6
        if     ($work -le 2e9)  { $preset = 4 }
        elseif ($work -le 2e10) { $preset = 5 }
        if ($script:Preset -gt 0) { $preset = $script:Preset }
        return @('-c:v', 'libsvtav1', '-preset', "$preset", '-svtav1-params', 'tune=0', '-pix_fmt', 'yuv420p10le')
    }
    $preset = $(if ($work -le 4e10) { 'slower' } else { 'slow' })
    return @('-c:v', 'libx264', '-preset', $preset, '-profile:v', 'high', '-pix_fmt', 'yuv420p')
}

function Invoke-Encode([string]$src, [string]$dst, [int]$videoKbps, $picture, $audio, [string[]]$encoder, [string]$workDir) {
    $filters = @()
    if ($picture.FpsExpr) { $filters += "fps=$($picture.FpsExpr)" }
    if ($picture.Resize)  { $filters += "scale=$($picture.Width):$($picture.Height):flags=lanczos,setsar=1" }

    $video = @('-map', '0:V:0')
    if ($filters.Count -gt 0) { $video += @('-vf', ($filters -join ',')) }
    $video += $encoder
    $video += @('-b:v', "${videoKbps}k")
    # Game recorders write variable frame timing. Without this ffmpeg snaps frames
    # to a fixed grid, which drops some and makes motion stutter.
    if (-not $picture.FpsExpr) { $video += @('-fps_mode', 'passthrough', '-enc_time_base', '1:90000') }

    $common = @('-hide_banner', '-loglevel', 'error', '-stats', '-y', '-i', $src)
    $passlog = Join-Path $workDir ('pass-{0}x{1}-{2:N0}' -f $picture.Width, $picture.Height, $picture.Fps)

    # The analysis does not depend on the bitrate, so retries reuse it.
    $twoPass = Test-Path -LiteralPath "$passlog-0.log"
    if (-not $twoPass) {
        Write-Host '    pass 1 of 2 (analysis)...' -ForegroundColor DarkGray
        $p1 = $common + $video + @('-pass', '1', '-passlogfile', $passlog, '-an', '-sn', '-dn', '-f', 'null', 'NUL')
        & $script:ffmpeg @p1 | Out-Host
        $twoPass = ($LASTEXITCODE -eq 0)
        if (-not $twoPass) { Remove-Item "$passlog*" -Force -ErrorAction SilentlyContinue }
        Write-Host ''
    }

    $tail = $audio.Args + @('-sn', '-dn', '-map_chapters', '-1', '-movflags', '+faststart', $dst)
    if ($twoPass) {
        Write-Host '    pass 2 of 2 (encoding)...' -ForegroundColor DarkGray
        $p2 = $common + $video + @('-pass', '2', '-passlogfile', $passlog) + $tail
    } else {
        Write-Host '    two-pass unavailable, encoding in one pass...' -ForegroundColor DarkGray
        $p2 = $common + $video + $tail
    }
    & $script:ffmpeg @p2 | Out-Host
    $ok = ($LASTEXITCODE -eq 0)
    Write-Host ''
    return $ok
}

function Compress-Video([string]$src) {
    $item = Get-Item -LiteralPath $src
    if ($item.PSIsContainer) { throw 'This is a folder, not a video file.' }
    $src = $item.FullName

    $limitBytes  = [math]::Floor($LimitMiB * 1MB)
    $ceiling     = $limitBytes - 16KB          # never exceed this
    $targetBytes = $limitBytes * 0.985         # aim here

    $info = Get-VideoInfo $src
    Write-Host ('  Source : {0}x{1}, {2:N2} fps, {3:N1} s, {4}, {5}' -f `
        $info.Width, $info.Height, $info.Fps, $info.Duration, $info.VideoCodec, (Format-Size $item.Length))

    # H.264 only plays in browsers (and so in Discord) as 8-bit 4:2:0.
    $okVideo = (@('hevc', 'av1') -contains $info.VideoCodec) -or
        ($info.VideoCodec -eq 'h264' -and @('yuv420p', 'yuvj420p') -contains $info.PixFmt)
    $okAudio = ($info.AudioCount -eq 0) -or (@('aac', 'mp3') -contains $info.AudioCodec)

    # Already small enough and already playable in Discord: nothing beats the original.
    if ($item.Length -le $ceiling -and $okVideo -and $okAudio -and $item.Extension -ieq '.mp4') {
        Write-Host '  Already fits and already plays in Discord - using the original untouched.' -ForegroundColor Green
        return $src
    }

    # Two dropped files can share a name (clip.mkv + clip.mp4): number the second.
    $name = $item.BaseName + '-discord'
    $dst = Join-Path $item.DirectoryName "$name.mp4"
    for ($i = 2; $script:outputs -contains $dst; $i++) { $dst = Join-Path $item.DirectoryName "$name-$i.mp4" }
    $workDir = Join-Path $env:TEMP ('discord-compress-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $workDir | Out-Null
    try {
        $result = $null

        # Small enough but in the wrong container (mkv, mov...): repackage without re-encoding.
        if ($item.Length -le ($ceiling * 0.97) -and $okVideo) {
            Write-Host '  Small enough already - repackaging as MP4 without re-encoding.'
            $tmp = Join-Path $workDir 'remux.mp4'
            $a = @('-hide_banner', '-loglevel', 'error', '-y', '-i', $src, '-map', '0:V:0', '-c:v', 'copy')
            if ($info.VideoCodec -eq 'hevc') { $a += @('-tag:v', 'hvc1') }
            if ($info.AudioCount -eq 0) { $a += '-an' }
            elseif ($okAudio) { $a += @('-map', '0:a:0', '-c:a', 'copy') }
            else { $a += @('-map', '0:a:0', '-c:a', 'aac', '-b:a', '192k', '-ac', '2') }
            $a += @('-sn', '-dn', '-map_chapters', '-1', '-movflags', '+faststart', $tmp)
            & $script:ffmpeg @a | Out-Host
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $tmp) -and (Get-Item -LiteralPath $tmp).Length -le $ceiling) {
                $result = $tmp
            } else {
                Write-Host '  Repackaging did not work for this file - re-encoding instead.' -ForegroundColor DarkYellow
            }
        }

        if (-not $result) {
            $totalKbps = $targetBytes * 8 / $info.Duration / 1000
            $audio = Select-Audio $info $totalKbps
            $overhead = [math]::Max(2, $totalKbps * 0.004)
            # The encoder usually lands 1-2% over what it is asked for, so aim a bit
            # low first; that normally saves a whole second encode. The encoder also
            # rejects bitrates above 100 Mbps (only reachable by clips of 1-2 s).
            $videoKbps = [math]::Min(($totalKbps - $overhead) * 0.985 - $audio.Kbps, 80000)
            if ($videoKbps -lt 30) {
                throw ('This video is too long ({0:N0} min) to fit in {1} MB at any watchable quality.' -f ($info.Duration / 60), $LimitMiB)
            }

            $picture = Select-Picture $info $videoKbps
            $encoder = Get-EncoderArgs $picture $info.Duration
            Write-Host ('  Output : {0}x{1}, {2:N2} fps, {3}, video {4:N0} kbps, audio {5}' -f `
                $picture.Width, $picture.Height, $picture.Fps, $Codec.ToUpper(), $videoKbps, $audio.Label)
            if ($picture.Starved) {
                Write-Host '  Note   : this video is very long for the size limit, so quality will be rough.' -ForegroundColor DarkYellow
            }

            $best = $null
            $boosted = $false
            $over = 0
            for ($attempt = 1; $attempt -le 8; $attempt++) {
                $tmp = Join-Path $workDir "attempt$attempt.mp4"
                Write-Host ('  Encoding (attempt {0}, video {1:N0} kbps)' -f $attempt, $videoKbps) -ForegroundColor Cyan
                $ok = Invoke-Encode $src $tmp ([int][math]::Floor($videoKbps)) $picture $audio $encoder $workDir
                if (-not $ok -or -not (Test-Path -LiteralPath $tmp)) { throw 'ffmpeg failed to encode this file (see the message above).' }
                $size = (Get-Item -LiteralPath $tmp).Length
                $perKbps = $info.Duration * 1000 / 8      # bytes produced per kbps

                if ($size -le $ceiling) {
                    # A second try can come out smaller; keep whichever used more of the space.
                    if (-not $best -or $size -gt (Get-Item -LiteralPath $best).Length) { $best = $tmp }
                    # Well under the limit: spend the leftover space once.
                    if ($size -lt ($limitBytes * 0.92) -and -not $boosted -and $over -eq 0 -and $videoKbps -lt 80000) {
                        $boosted = $true
                        $extra = ($targetBytes - $size) / $perKbps * 0.9
                        if ($extra -ge ($videoKbps * 0.03)) {
                            Write-Host ('    came out at {0}, room to spare - going again at a higher bitrate.' -f (Format-Size $size)) -ForegroundColor DarkGray
                            $videoKbps = [math]::Min($videoKbps + $extra, 80000)
                            continue
                        }
                    }
                    break
                }

                if ($best) { break }    # the boost overshot; keep the earlier result
                Write-Host ('    came out at {0}, over the limit - going again slightly lower.' -f (Format-Size $size)) -ForegroundColor DarkGray
                $over++
                if ($over -ge 2) {
                    # The encoder cannot get this picture any smaller: use a smaller one.
                    $smaller = Select-Picture $info $videoKbps $picture.PixelRate
                    if ($smaller) {
                        $picture = $smaller
                        $encoder = Get-EncoderArgs $picture $info.Duration
                        $over = 0
                        Write-Host ('    switching to {0}x{1}, {2:N2} fps' -f $picture.Width, $picture.Height, $picture.Fps) -ForegroundColor DarkGray
                        continue
                    }
                }
                $cut = ($size - $targetBytes) / $perKbps * 1.1
                $videoKbps = [math]::Max([math]::Min($videoKbps - $cut, $videoKbps * 0.97), $videoKbps * 0.5)
                if ($videoKbps -lt 20) { break }
            }
            if (-not $best) { throw "Could not get this video under $LimitMiB MB." }
            $result = $best
        }

        try {
            Move-Item -LiteralPath $result -Destination $dst -Force
        } catch {
            # Source folder not writable (read-only share, etc.): fall back to the Desktop.
            $dst = Join-Path ([Environment]::GetFolderPath('Desktop')) (Split-Path -Leaf $dst)
            Move-Item -LiteralPath $result -Destination $dst -Force
        }
        $final = Get-Item -LiteralPath $dst
        Write-Host ('  Done   : {0}  ({1} -> {2})' -f $final.Name, (Format-Size $item.Length), (Format-Size $final.Length)) -ForegroundColor Green
        return $final.FullName
    } finally {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------- main ----

$outputs = @()
$failed = 0
try {
    $script:ffmpeg = Find-Tool 'ffmpeg'
    $script:ffprobe = Find-Tool 'ffprobe'

    # Double-clicked with nothing dropped on it: ask for files instead.
    if (-not $Paths -or $Paths.Count -eq 0) {
        Add-Type -AssemblyName System.Windows.Forms
        $dialog = New-Object System.Windows.Forms.OpenFileDialog
        $dialog.Title = 'Choose video(s) to compress for Discord'
        $dialog.Multiselect = $true
        $dialog.Filter = 'Videos|*.mp4;*.mkv;*.mov;*.webm;*.avi;*.wmv;*.m4v;*.ts;*.flv;*.mpg;*.mpeg|All files|*.*'
        if ($dialog.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { exit 0 }
        $Paths = $dialog.FileNames
    }

    $started = Get-Date
    $n = 0
    foreach ($p in $Paths) {
        $n++
        Write-Host ''
        Write-Host ("[{0}/{1}] {2}" -f $n, $Paths.Count, (Split-Path -Leaf $p)) -ForegroundColor White
        try {
            $outputs += Compress-Video $p
        } catch {
            $failed++
            Write-Host ("  FAILED : {0}" -f $_.Exception.Message) -ForegroundColor Red
        }
    }

    Write-Host ''
    Write-Host ('Finished in {0:N0} s.' -f ((Get-Date) - $started).TotalSeconds)
} catch {
    $failed++
    Write-Host ("ERROR: {0}" -f $_.Exception.Message) -ForegroundColor Red
}

if ($Quiet) {
    $outputs
    exit $failed
}

if ($outputs.Count -gt 0) {
    try {
        Set-Clipboard -LiteralPath $outputs
        Write-Host 'Copied to the clipboard - press Ctrl+V in Discord to send.' -ForegroundColor Green
    } catch { }
    try { Start-Process explorer.exe -ArgumentList ('/select,"{0}"' -f $outputs[-1]) } catch { }
    try { [Console]::Beep(880, 150) } catch { }
}

if ($failed -gt 0) {
    Write-Host ''
    Read-Host 'Press Enter to close' | Out-Null
} else {
    Start-Sleep -Seconds 4
}
