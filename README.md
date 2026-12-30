# Trackcoon

Trackcoon is a native macOS app for preparing live sets. Combine tempo maps from individual songs, line up backing tracks, check for false stereo and convert batches of audio files before importing them into a DAW such as Pro Tools.

[Download Trackcoon for macOS](https://github.com/enothic/Trackcoon/releases) · [Report an issue](https://github.com/enothic/Trackcoon/issues)

## Install

1. Open [Releases](https://github.com/enothic/Trackcoon/releases) and check the macOS requirements for the build.
2. Download the packaged app from **Assets**. The automatically generated source archives are for developers.
3. Open the download and drag **Trackcoon.app** into **Applications**.

You don't need Xcode to run a release build.

## Choose a tool

| Tool | Use it to | Output |
| --- | --- | --- |
| **MIDI Merge** | Arrange songs, set gaps and edit markers | A Type 1 MIDI file containing the session tempo map, time signatures and markers |
| **Audio Merge** | Place stems on a MIDI setlist or an audio-only timeline | One audio file per output track in a new `Audio Merge` folder |
| **Stereo Analyzer** | Find stereo files that may contain a single mono source | A new `_fixed` folder with mono extractions and unchanged copies |
| **Audio Converter** | Change sample rate, bit depth or container across a batch | A new `_converted` folder with the converted files |

## Prepare a set for Pro Tools

### 1. Build the setlist

Drop one MIDI file per song into **MIDI Merge**. Drag rows into show order and check the bar counts, tempos and diagnostics. Use **Session Settings** to set the initial offset, the gap between songs and the marker templates. You can override the gap for individual songs.

Trackcoon accepts Type 0 and Type 1 MIDI files with ticks-per-quarter-note (PPQ) timing. Songs can use different PPQ resolutions. The default boundary labels are `{name} START` and `{name} END`. For numbered cues, try `{index:02}. {name} START`. Review the original markers in the inspector before exporting.

**MIDI Merge exports a conductor map.** Instrument notes and controller performances are outside the scope of the export.

### 2. Link the stems

In **Audio Merge**, select **MIDI Setlist** and drop in the song folders. Start with one folder per song and use consistent stem names across folders. Export stems from the same origin within each song, including any leading silence.

For example, assign both songs’ kick stems to `Kick` and their bass stems to `Bass`. Trackcoon writes a continuous `Kick` file and a continuous `Bass` file. Give separate microphones distinct output names if you want to keep them on separate tracks.

Check **Track Map** for missing parts and resolve any ambiguous assignments. Each output track must have a consistent channel count. Use **Apply Links** before the final MIDI export so the setlist accounts for the audio lengths. If a stem outlasts the MIDI, Trackcoon extends the song by whole bars at its final tempo and meter.

### 3. Export and import

Choose an output format in the Audio Merge inspector. Export the audio and the updated MIDI setlist, then import both at the same session origin. Each track includes silence before its first clip and between clips. It ends at the end of its last clip, so exported tracks can have different lengths.

**Working without MIDI?** Choose **Audio Only**, check the song order and set the gap in seconds. The longest source file in each song determines when the next song can start, including any recorded silence.

## Check stereo files

Drop WAV files or folders into **Stereo Analyzer**. Filter the list to inspect mono candidates and review the planned action for each file. Only **dual mono** guarantees that both channels are sample-identical. Listen before reducing a panned, delayed or otherwise ambiguous signal to mono.

**Export All** includes rows hidden by filters or search. Files marked **Keep** or **Review** are copied unchanged. For mono extraction, choose the left, right or louder channel, or average the channels. Averaging opposite-polarity channels can cancel the signal.

## Convert audio

**Audio Converter** and **Audio Merge** read WAV, BWF, RF64 and AIFF files. Output options include WAV/RF64 and integer PCM AIFF. Use WAV for 32-bit floating-point output.

By default, the batch uses the lowest source sample rate and the highest source bit depth. For example, a 48 kHz / 24-bit file and a 44.1 kHz / 16-bit file resolve to 44.1 kHz / 24-bit. In Audio Converter, choose **Original** independently for sample rate or bit depth to retain that property per file.

Use **Preserve subfolders** to keep files with identical names in separate directories. Review the conversion preview before starting the batch.

## Working with files

- **+** adds files. You can also drag them from Finder.
- **−** or **Delete** removes the selection from the current list.
- **Clear All** asks for confirmation before clearing the entire list, including hidden rows.
- Removing entries leaves source files on disk. Audio exports use new folders. Choose a different destination if an output folder already exists.

## Development

Open [Trackcoon.xcodeproj](Trackcoon.xcodeproj) in Xcode and run the **Trackcoon** scheme. The SwiftUI and AppKit views live in [Trackcoon](Trackcoon). The local [TrackcoonCore](Packages/TrackcoonCore) package contains MIDI parsing, validation, timeline construction, audio analysis and rendering. Its manifest requires Swift tools 6.4 or later.

Run the core tests on macOS from the repository root.

```sh
swift test --package-path Packages/TrackcoonCore
swift test --package-path Packages/TrackcoonCore -c release
```

The repository includes a [.swift-format](.swift-format) configuration with four-space indentation and a 120-column line length.
