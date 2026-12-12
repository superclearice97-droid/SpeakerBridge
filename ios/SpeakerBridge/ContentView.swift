import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import SpeakerBridgeCore

struct ContentView: View {
    @EnvironmentObject var m: AppModel
    @State private var importing = false
    @State private var askMic = false
    @State private var micNote: String?
    @State private var copied = false

    private var busy: Bool { m.streaming || !m.lab.isEmpty }

    var body: some View {
        NavigationStack {
            List {
                speakers
                music
                inStep
                check
                about
            }
            .navigationTitle("SpeakerBridge")
            .toolbar {
                Button(m.scanning ? "Scanning…" : "Scan") { m.scan() }.disabled(m.scanning || busy)
            }
            .refreshable { if !busy { m.scan() } }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
                if case let .success(urls) = result { m.importFiles(urls) }
            }
            .alert("Use the microphone?", isPresented: $askMic) {
                Button("Use microphone") { requestMic() }
                Button("Not now", role: .cancel) {}
            } message: {
                Text("SpeakerBridge will use this iPhone's microphone to time the speakers: each one plays clicks for about " +
                     "15 seconds while it listens. The recording stays in the phone's memory, is cleared as soon as each " +
                     "speaker is measured, and is never saved or sent anywhere.\n\nPut the phone where you listen, set the " +
                     "speakers to a normal volume, keep the room quiet and this screen open until it finishes.")
            }
        }
    }

    // ------------------------------------------------------------------ speakers

    private var speakers: some View {
        Section {
            if m.devices.isEmpty {
                Text(m.scanning ? "Looking for speakers on your Wi-Fi…" : (m.scanNote ?? "Tap Scan to look for speakers."))
                    .foregroundStyle(.secondary)
            }
            ForEach(m.devices.filter { $0.status != "not_speaker" }) { d in SpeakerRow(d: d, busy: busy) }
        } header: {
            Text("Speakers")
        } footer: {
            Text("Tick the speakers to play on. Google Cast and DLNA speakers can play; AirPlay-only ones can't yet. " +
                 "Speakers in one Google Home group stay perfectly in sync by themselves.")
        }
    }

    // ------------------------------------------------------------------ music

    private var music: some View {
        Section {
            if m.tracks.isEmpty {
                Text("Add songs you own (MP3, AAC/M4A, WAV, FLAC, AIFF). Apple Music songs can't be added: Apple doesn't let other apps play them.")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(m.tracks.enumerated()), id: \.element) { i, url in
                Button {
                    m.play(i)
                } label: {
                    HStack {
                        Image(systemName: m.trackIndex == i ? (m.musicPlaying ? "speaker.wave.2.fill" : "pause.fill") : "music.note")
                            .frame(width: 22)
                        Text(url.deletingPathExtension().lastPathComponent).lineLimit(1)
                    }
                }
                .disabled(m.pickedDevices.isEmpty || !m.lab.isEmpty)
                .swipeActions { Button("Remove", role: .destructive) { m.removeTrack(url) } }
            }
            Button("Add music…") { importing = true }
            if m.streaming {
                HStack(spacing: 28) {
                    Button { m.previous() } label: { Image(systemName: "backward.fill") }
                    Button { m.pauseResume() } label: { Image(systemName: m.musicPlaying ? "pause.fill" : "play.fill") }
                    Button { m.next() } label: { Image(systemName: "forward.fill") }
                    Spacer()
                    Text(time(m.position) + (m.duration > 0 ? " / " + time(m.duration) : "")).monospacedDigit().foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                Button("Stop playing on the speakers", role: .destructive) { m.stopStreaming() }
            } else {
                Button(m.pickedDevices.isEmpty ? "Tick a speaker to play on" : "Play on \(m.pickedDevices.count) speaker\(m.pickedDevices.count == 1 ? "" : "s")") {
                    m.startStreaming(at: m.tracks.isEmpty ? nil : 0)
                }
                .disabled(m.pickedDevices.isEmpty || !m.lab.isEmpty || m.tracks.isEmpty)
            }
            if let note = m.musicNote { Text(note).foregroundStyle(.red).font(.footnote) }
            ForEach(m.streamLines, id: \.self) { Text($0).font(.footnote) }
        } header: {
            Text("Music")
        } footer: {
            Text("Songs are sent only over your Wi-Fi, to the speakers you ticked. Keep SpeakerBridge open while it plays: " +
                 "iPhone pauses apps in the background. Speakers buffer a second or two, so it suits music rather than video.")
        }
    }

    // ------------------------------------------------------------------ in step

    private var inStep: some View {
        Section {
            if m.lab == "mic" {
                Button("Stop listening", role: .destructive) { m.stopLab() }
            } else {
                Button(m.pickedDevices.count < 2 ? "Microphone line-up needs two speakers" : "Line up with microphone (\(m.pickedDevices.count))") {
                    micNote = nil
                    askMic = true
                }
                .disabled(m.pickedDevices.count < 2 || busy)
            }
            Button(m.lab == "clicks" ? "Stop sync clicks" : "Play sync clicks") { m.toggleClicks() }
                .disabled(m.pickedDevices.isEmpty || (busy && m.lab != "clicks"))
            Button(m.lab == "test" ? "Playing the test sound…" : "Play test sound") { m.testSound() }
                .disabled(m.pickedDevices.isEmpty || busy)
            if let micNote { Text(micNote).foregroundStyle(.red).font(.footnote) }
            ForEach(m.labLines, id: \.self) { Text($0).font(.footnote) }
        } header: {
            Text("In step")
        } footer: {
            Text("Speakers buffer for different lengths of time, so at first they play apart. Each ticked speaker's delay " +
                 "holds it back so it waits for the slowest. The microphone line-up works the delays out for you; or play " +
                 "sync clicks and raise the delay of the speaker that clicks first until you hear one click. Delays are saved " +
                 "and can be changed while music plays. While playing, each speaker's clock drift is corrected automatically.")
        }
    }

    // ------------------------------------------------------------------ check, about

    private var check: some View {
        Section {
            Button(copied ? "Report copied" : "Copy report") {
                UIPasteboard.general.string = m.report()
                copied = true
            }
        } header: {
            Text("If a speaker won't play")
        } footer: {
            Text("The report lists what each speaker was offered and how it answered (speaker names, models and local " +
                 "addresses; no audio). It's only copied to your clipboard, never sent anywhere. Under each ticked speaker, " +
                 "Route shows how SpeakerBridge reaches it: \"auto\" tries each way until one plays; tap it to choose one yourself.")
        }
    }

    private var about: some View {
        Section {
            Text("SpeakerBridge has no account, no cloud service and no analytics. It finds speakers on your Wi-Fi, sends " +
                 "your music only to the ones you pick, and keeps its settings (delays, verified speakers) on this iPhone. " +
                 "The microphone is used only for the line-up, only after you agree, and the recording is never saved or sent.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func requestMic() {
        let answer: (Bool) -> Void = { granted in
            DispatchQueue.main.async {
                if granted { m.lineUpWithMicrophone() }
                else { micNote = "The microphone wasn't allowed, so the speakers can't be timed. Allow it in Settings → SpeakerBridge → Microphone, or line them up by ear with sync clicks." }
            }
        }
        if #available(iOS 17.0, *) { AVAudioApplication.requestRecordPermission(completionHandler: answer) }
        else { AVAudioSession.sharedInstance().requestRecordPermission(answer) }
    }

    private func time(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
}

struct SpeakerRow: View {
    @EnvironmentObject var m: AppModel
    let d: Device
    let busy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if d.canPlay {
                    Image(systemName: m.picked.contains(d.key) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(m.picked.contains(d.key) ? Color.accentColor : .secondary)
                        .font(.title3)
                }
                VStack(alignment: .leading) {
                    Text(d.name.isEmpty ? "(unnamed)" : d.name).font(.body)
                    Text([d.manufacturer, d.model].filter { !$0.isEmpty }.joined(separator: " ") + (d.isCastGroup ? " · Google Home group" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(d.protocolOrder.map { m.compat.info($0).label }.joined(separator: " · "))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Text(statusLabel).font(.caption2).foregroundStyle(statusColor)
            }
            .contentShape(Rectangle())
            .onTapGesture { if d.canPlay && !busy { m.togglePicked(d) } }
            if m.picked.contains(d.key) {
                HStack(spacing: 8) {
                    ForEach([-100, -10, 10, 100], id: \.self) { step in
                        Button(step > 0 ? "+\(step)" : "\(step)") { m.changeDelay(d, by: step) }
                            .buttonStyle(.bordered).controlSize(.mini)
                            .disabled(step < 0 && (m.delays[d.key] ?? 0) == 0)
                    }
                    Text("delay \(m.delays[d.key] ?? 0) ms").font(.caption).monospacedDigit()
                }
                if Route.possible(d).count > 1 {
                    Button("Route: " + (Route.byId(m.forced[d.key])?.label ?? "auto")) { m.cycleRoute(d) }
                        .font(.caption).buttonStyle(.borderless).disabled(busy)
                }
                Button(m.verified.contains(d.key) ? "Verified ✓ (tap to undo)" : "I heard it play") { m.toggleVerified(d) }
                    .font(.caption).buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
    }

    private var statusLabel: String {
        switch d.status {
        case "verified": return "VERIFIED"
        case "group": return "CAST GROUP"
        case "ready_to_test": return d.canPlay ? "READY" : "AIRPLAY ONLY"
        case "control_only": return "CONTROL ONLY"
        default: return ""
        }
    }

    private var statusColor: Color {
        switch d.status {
        case "verified": return .green
        case "group": return .blue
        case "ready_to_test": return d.canPlay ? .orange : .secondary
        default: return .secondary
        }
    }
}
