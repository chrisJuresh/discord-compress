# discord-compress

A desktop icon for Windows. Drop videos on it and each one is compressed to just under Discord's free upload limit (20 MB per file), at the best quality that fits.

When it finishes, the results are on your clipboard, so you can press Ctrl+V in Discord. They are also saved next to the originals as `<name>-discord.mp4`. Your original files are never changed.

## Install

1. Install [ffmpeg](https://ffmpeg.org/):

   ```powershell
   winget install Gyan.FFmpeg
   ```

2. Download this repository (**Code > Download ZIP**, then extract it) or clone it, and put the folder somewhere permanent.

3. In that folder, run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\install.ps1
   ```

This creates a **Discord Compress** icon on your desktop. Drop videos on it, or double-click it to pick files. If you move the folder, run the installer again.

## What it does

- **Leaves good files alone.** An MP4 that already fits and uses a format Discord plays is used as it is. A small file in another container, such as MKV, is repackaged without re-encoding when possible.
- **Encodes with two-pass 10-bit AV1**, which looks much better than H.264 at the same size.
- **Keeps the resolution and frame rate for as long as it can.** A 1440p60 clip stays 1440p60 up to about 70 seconds, and a 1080p60 clip stays 1080p60 up to about 2 minutes. Longer videos step down in resolution first, and only drop to half the frame rate at 720p and below.
- **Keeps the original frame timing.** Game recorders often write uneven frame timing, and forcing it onto a fixed grid drops frames and causes stutter.
- **Handles stretched 4:3 recordings** by building the display stretch into the picture, when the recording is flagged that way.
- **Retries if the result is too big**, using a smaller picture if the encoder can't reach the target.

Encoding is slow because it favours quality. A 31-second 1440p60 clip took about 4 minutes on a busy Ryzen 7 5800X3D.

## Settings

Edit the defaults at the top of `discord-compress.ps1`:

| Setting | Default | Meaning |
|---|---|---|
| `$LimitMiB` | `20` | Upload limit. Use `10` if Discord says the file is too large. |
| `$Codec` | `'av1'` | Use `'h264'` if someone can't play AV1. It looks worse at the same size. |
| `$MaxShortSide` | `1440` | Highest output resolution. |
| `$Preset` | `0` (automatic) | AV1 encoder effort. Lower is slower. `3` took 2.5x the CPU time of `5` for +0.6 VMAF. |
| `$MixAllAudio` | off | Mixes all audio tracks together instead of keeping only the first. |

You can also run it from a terminal:

```powershell
.\discord-compress.ps1 -LimitMiB 10 -Codec h264 "C:\path\to\clip.mp4"
```

## How the resolution rule was chosen

The rule comes from 5-second slices of two game recordings, encoded at several resolutions and scored with VMAF against the original. The larger picture kept winning down to about 0.0085 bits per pixel, and just below that the encoder could no longer hit its target size. The script switches at 0.010. That is a small sample of game footage, so other kinds of video may have a different ideal point.

## Limitations

- Windows only. Tested on Windows 11 with ffmpeg 8.1.1.
- Discord has changed its upload limit before and may do so again.
- HDR video is not converted to SDR.

Not affiliated with or endorsed by Discord.
