import SwiftUI
import VerodromeKit

struct PlaybackSettingsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @ObservedObject private var aacSupport = AACSupport.shared

    var body: some View {
        Form {
            Section {
                Picker("On Wi-Fi", selection: $settings.streamingQualityWifi) {
                    ForEach(AudioTranscodeQuality.choices) { quality in
                        Text(quality.displayName).tag(quality)
                    }
                }
                .pickerStyle(.navigationLink)
                .onChange(of: settings.streamingQualityWifi) { _, quality in
                    settings.save()
                    aacSupport.askAgain(for: quality)
                }

                Picker("On Cellular", selection: $settings.streamingQualityCellular) {
                    ForEach(AudioTranscodeQuality.choices) { quality in
                        Text(quality.displayName).tag(quality)
                    }
                }
                .pickerStyle(.navigationLink)
                .onChange(of: settings.streamingQualityCellular) { _, quality in
                    settings.save()
                    aacSupport.askAgain(for: quality)
                }
            } header: {
                Text("Transcode Lossless")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Live-convert FLAC, WAV, and other lossless files to MP3 or AAC while streaming. At the same bitrate, AAC usually sounds a little better. Already-compressed tracks stay original, and so does a song you have downloaded in better quality. Transcoded tracks are downloaded into the local cache so scrubbing does not re-hit the server. Requires server transcoding (for example ffmpeg on Navidrome).")
                    AACRefusalNote(
                        qualities: [settings.streamingQualityWifi, settings.streamingQualityCellular],
                        isStreaming: true
                    )
                }
            }

            Section {
                Toggle("Gapless Playback", isOn: $settings.gaplessPlaybackEnabled)
                    .onChange(of: settings.gaplessPlaybackEnabled) { _, _ in settings.save() }

                Toggle("Crossfade", isOn: $settings.crossfadeEnabled)
                    .onChange(of: settings.crossfadeEnabled) { _, _ in settings.save() }

                if settings.crossfadeEnabled {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Duration")
                            Spacer()
                            Text("\(Int(settings.crossfadeDurationSeconds.rounded())) s")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $settings.crossfadeDurationSeconds, in: 1...12, step: 1) { editing in
                            // Persist on release rather than on every step of the drag.
                            if !editing { settings.save() }
                        }
                    }
                }
            } header: {
                Text("Transitions")
            } footer: {
                Text("Gapless keeps albums seamless by preloading the next track. Crossfade overlaps the two instead, and takes over from gapless when both are on. Neither applies while repeating one track.")
            }

            Section {
                Toggle("Continue on Other Devices", isOn: $settings.queueSyncEnabled)
                    .onChange(of: settings.queueSyncEnabled) { _, _ in settings.save() }
            } header: {
                Text("Queue")
            } footer: {
                Text("Your server keeps the queue you are playing. Open Verodrome on another device that uses the same account and it offers to continue from the same place. Other apps that store a queue on the server share it too.")
            }

            Section {
                Toggle("Auto Radio Continuation", isOn: $settings.radioContinuationEnabled)
                    .onChange(of: settings.radioContinuationEnabled) { _, _ in settings.save() }
            } footer: {
                Text("When a queue of songs is nearly finished and Repeat is off, Verodrome appends a radio section of similar songs from the server. For artist queues it keeps related artists (not the same catalog again) and can pad with other artists in matching genres when similar results are thin. Turn this off to stop at the end of the original queue.")
            }

            Section {
                ClearQueueButton(title: "Clear Queue")
            } footer: {
                Text("Verodrome reopens on the queue you left playing. Clearing it stops playback and starts the next launch empty.")
            }

            Section {
                Toggle("Replay Gain", isOn: $settings.replayGainEnabled)
                    .onChange(of: settings.replayGainEnabled) { _, isOn in
                        settings.save()
                        VerodromeKit.shared.player?.setReplayGainEnabled(isOn)
                    }
            } header: {
                Text("Volume")
            } footer: {
                Text("Levels playback using the gain tags in your files. Tracks without tags play unchanged.")
            }

            Section {
                Picker("Count Play", selection: $settings.scrobbleTiming) {
                    ForEach(ScrobbleTiming.allCases) { timing in
                        Text(timing.displayName).tag(timing)
                    }
                }
                .pickerStyle(.navigationLink)
                .onChange(of: settings.scrobbleTiming) { _, _ in settings.save() }
            } header: {
                Text("Scrobbling")
            } footer: {
                Text("When a track has played far enough to report to your server as a play. Plays that happen offline are held and sent on the next connection. Never also stops Verodrome from counting plays on this device.")
            }

            Section {
                Toggle("Live Playback Status", isOn: $settings.playbackReportEnabled)
                    .onChange(of: settings.playbackReportEnabled) { _, _ in settings.save() }
            } footer: {
                Text("Shows your server what is playing on this device, whether it is paused, and where you are in the song. Servers that pass this on to services such as Last.fm do that too. Turn it off and the server only hears about plays once they count.")
            }
        }
        .verodromePlainList()
        .navigationTitle("Playback")
    }
}

/// Says so when AAC is picked and the server turned out not to make it, or not in time.
struct AACRefusalNote: View {
    let qualities: [AudioTranscodeQuality]
    /// Downloads have time to wait for a slow start.
    var isStreaming = false
    @ObservedObject private var aacSupport = AACSupport.shared

    var body: some View {
        if qualities.contains(where: \.isAAC) {
            if aacSupport.has(.refuses, for: aacSupport.currentServer) {
                Text("Your server can’t convert to AAC right now, so songs are converted to MP3 at the same bitrate instead.")
            } else if isStreaming, aacSupport.has(.late, for: aacSupport.currentServer) {
                Text("Your server sends AAC only once a whole song is converted. So a song you start yourself plays as MP3 at the same bitrate, and the songs after it as AAC.")
            }
        }
    }
}
