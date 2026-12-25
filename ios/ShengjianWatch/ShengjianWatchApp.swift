import SwiftUI

@main
struct ShengjianWatchApp: App {
    @State private var talk = WatchConversation()
    @Environment(\.scenePhase) private var scene

    var body: some Scene {
        WindowGroup {
            WristDialogue(talk: talk)
                .onChange(of: scene, initial: true) { _, phase in
                    switch phase {
                    case .active: talk.resume()
                    case .background: talk.suspend()
                    default: break // A system microphone prompt temporarily makes the app inactive.
                    }
                }
        }
    }
}

private extension Color {
    static let jade = Color(red: 0.49, green: 0.91, blue: 0.78)
    static let deepJade = Color(red: 0.07, green: 0.40, blue: 0.34)
}

private struct WristDialogue: View {
    @Bindable var talk: WatchConversation
    @Environment(\.isLuminanceReduced) private var dim
    @State private var followLatest = true

    var body: some View {
        Group {
            if let value = talk.snapshot, value.stage != .inactive, talk.online || !value.lines.isEmpty {
                conversation(value)
            } else {
                disconnected
            }
        }
        .background {
            if !dim {
                LinearGradient(colors: [.deepJade.opacity(0.48), .black], startPoint: .topLeading, endPoint: .bottom)
                    .ignoresSafeArea()
            }
        }
        .tint(.jade)
    }

    private var disconnected: some View {
        ScrollView {
            VStack(spacing: 8) {
                Image(systemName: "iphone").font(.title2).foregroundStyle(Color.jade)
                Text(tr("w_title")).font(.headline)
                Text(tr(talk.online ? "w_join" : "w_link"))
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if !talk.issue.isEmpty { message(talk.issue) }
                Button(action: talk.retry) { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.glass).controlSize(.small)
                    .accessibilityLabel(tr("w_reconnect")).accessibilityIdentifier("watch.retry")
            }
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func conversation(_ value: DuoSnapshot) -> some View {
        VStack(spacing: 0) {
            // Share the clock row instead of reserving a second toolbar.
            HStack(spacing: 4) {
                Image(systemName: talk.online ? "applewatch" : "iphone.slash")
                    .foregroundStyle(talk.online ? Color.jade : .orange)
                Text(value.watchLanguage.uppercased())
                Image(systemName: "arrow.left.arrow.right").font(.system(size: 9))
                Text(value.phoneLanguage.uppercased())
                Spacer(minLength: 0)
            }
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .padding(.leading, 20).padding(.top, 13).frame(height: 36)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let name = value.serviceName {
                        Label(value.captionsOnly ? name + " · " + tr("w_captions_only") : name,
                              systemImage: "cloud")
                            .font(.caption2).foregroundStyle(Color.jade)
                            .frame(maxWidth: .infinity).padding(.vertical, 3)
                            .accessibilityIdentifier("watch.provider")
                    }
                    if value.lines.isEmpty && value.message.isEmpty && talk.issue.isEmpty {
                        Text(tr("w_ready"))
                            .font(.footnote).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                    }
                    ForEach(value.lines) { line in
                        if !line.original.isEmpty || !line.translation.isEmpty {
                            bubble(line, systemSpeech: value.usesSystemSpeech)
                        }
                    }
                    if !talk.issue.isEmpty { message(talk.issue) }
                    if !value.message.isEmpty { message(value.message) }
                    Color.clear.frame(height: 1).id(DuoScrollAnchor.bottom)
                }
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .privacySensitive()
            }
            .frame(maxHeight: .infinity)
            .clipped()
            .followDuoTranscript(sessionID: value.sessionID, followLatest: $followLatest)
            .overlay(alignment: .bottomTrailing) {
                if !followLatest {
                    Button { followLatest = true } label: {
                        Image(systemName: "arrow.down.circle.fill").font(.title3)
                            .frame(width: 34, height: 34)
                            .background(.black.opacity(0.8), in: Circle())
                    }
                    .buttonStyle(.plain).accessibilityLabel(tr("latest"))
                    .accessibilityIdentifier("watch.latest")
                }
            }
            controls
        }
        .ignoresSafeArea(.container, edges: .vertical)
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.caption2).foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 5)
    }

    private func bubble(_ line: DuoLine, systemSpeech: Bool) -> some View {
        let mine = line.speaker == .watch
        let translated = !mine && !line.translation.isEmpty
        let icon = Image(systemName: mine ? "applewatch" : "iphone")
        return VStack(alignment: .leading, spacing: 2) {
            if !line.original.isEmpty {
                Text("\(icon) \(line.original)")
                    .font(translated ? .caption2 : .body)
                    .foregroundStyle(translated ? .secondary : .primary)
            }
            if translated && systemSpeech {
                Button { talk.replay(line.translation) } label: {
                    Text("\(line.translation) \(Image(systemName: "speaker.wave.1"))")
                        .font(.body.weight(.medium)).foregroundStyle(Color.jade)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.plain).accessibilityHint(tr("w_replay"))
            } else if translated {
                Text(line.translation).font(.body.weight(.medium)).foregroundStyle(Color.jade)
            } else if !line.translation.isEmpty {
                Text(line.translation).font(.caption2).foregroundStyle(.secondary)
            }
            if line.failed == true { message(tr("w_failed")) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 5).padding(.vertical, 4)
        .background(mine ? Color.white.opacity(0.065) : Color.deepJade.opacity(0.23),
                    in: .rect(cornerRadius: 10))
        .padding(.bottom, 4)
    }

    private var controls: some View {
        HStack(spacing: 5) {
            if !talk.online || talk.canCancel {
                Button {
                    if talk.online { talk.cancel() } else { talk.dismissTranscript() }
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 32, height: 32)
                        .background(.white.opacity(0.13), in: Circle())
                }
                .accessibilityLabel(tr(talk.online ? "w_cancel" : "w_dismiss"))
                .accessibilityIdentifier(talk.online ? "watch.cancel" : "watch.dismissTranscript")
            } else if talk.snapshot?.captionsOnly == true {
                Image(systemName: "captions.bubble")
                    .foregroundStyle(.secondary).frame(width: 32, height: 32)
                    .accessibilityLabel(tr("w_captions_only"))
            } else {
                Button { talk.readIncoming.toggle() } label: {
                    Image(systemName: talk.readIncoming ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .foregroundStyle(talk.readIncoming ? Color.jade : .secondary)
                        .frame(width: 32, height: 32)
                        .background(.white.opacity(0.13), in: Circle())
                }
                .accessibilityLabel(tr("w_reader"))
                .accessibilityAddTraits(talk.readIncoming ? .isSelected : [])
                .accessibilityIdentifier("watch.speech")
            }
            if talk.online {
                let enabled = talk.recording || talk.canSpeak
                Button(action: talk.tap) {
                    HStack(spacing: 4) {
                        Image(systemName: talk.recording ? "stop.fill" : talk.canSpeak ? "mic.fill" : "waveform")
                        if talk.recording {
                            Text(talk.elapsedText).monospacedDigit()
                            if !dim {
                                ProgressView(value: talk.level).frame(maxWidth: 28).tint(.white)
                            }
                        } else {
                            Text(talk.status)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .background(talk.recording ? Color.red : enabled ? Color.deepJade : .white.opacity(0.08),
                                in: Capsule())
                }
                .disabled(!enabled)
                .accessibilityLabel(talk.recording ? tr("w_finish") : talk.status)
                .accessibilityValue(talk.recording ? talk.elapsedText : "")
                .accessibilityIdentifier("watch.talk")
            } else {
                Button(action: talk.retry) {
                    Label(tr("w_reconnect"), systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(Color.deepJade, in: Capsule())
                }
                .accessibilityHint(tr("w_disconnected"))
                .accessibilityIdentifier("watch.retry")
            }
        }
        .font(.system(size: 13, weight: .semibold, design: .rounded))
        .lineLimit(1).minimumScaleFactor(0.7)
        .buttonStyle(.plain)
        .padding(.horizontal, 17).padding(.top, 2).padding(.bottom, 7)
        .fixedSize(horizontal: false, vertical: true)
    }
}
