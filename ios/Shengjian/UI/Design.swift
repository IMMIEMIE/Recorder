import SwiftUI

extension Color {
    // Same adaptive jade and paper colors as Android ShengjianTheme.
    private static func ink(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
    static let jade = ink(0x246E61, 0x91D5C3)
    static let deepJade = ink(0x1C7564, 0x217966)
    static let paper = ink(0xF8FAF7, 0x101814)
    static let sage = ink(0xC2EEE1, 0x205146)
    static let rose = ink(0xAC3646, 0xB63850)
}

struct PaperBackground: View {
    var body: some View {
        ZStack {
            Color.paper
            RadialGradient(colors: [.sage.opacity(0.68), .clear], center: UnitPoint(x: 0.88, y: 0.05), startRadius: 0, endRadius: 380)
            RadialGradient(colors: [.sage.opacity(0.36), .clear], center: UnitPoint(x: 0.02, y: 0.91), startRadius: 0, endRadius: 290)
        }.ignoresSafeArea()
    }
}

/// A quiet waveform at rest, animated by the input level during capture.
struct VoiceTrace: View {
    var level: Float = 0
    var live = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 24, paused: reduced || !live)) { timeline in
            Canvas { context, size in
                let count = 39
                let phase = live && !reduced ? timeline.date.timeIntervalSinceReferenceDate * 6 : 0
                let step = size.width / CGFloat(count)
                for index in 0..<count {
                    let x = Double(index - count / 2)
                    let envelope = exp(-pow(x / 12, 2))
                    let wave = 0.5 + 0.5 * cos(x * 0.88 + phase) * cos(x * 0.19 - phase * 0.37)
                    let gain = live ? 0.22 + min(1, Double(level) * 5) * 0.76 : 0.86
                    let width = max(2, step * 0.55)
                    let height = max(width, size.height * envelope * (wave * 0.9 + 0.1) * gain)
                    let rect = CGRect(x: (CGFloat(index) + 0.5) * step - width / 2, y: (size.height - height) / 2,
                                      width: width, height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: width / 2),
                                 with: .color(.jade.opacity(0.18 + 0.82 * envelope)))
                }
            }
        }.accessibilityHidden(true)
    }
}

struct WelcomeView: View {
    let finish: (Bool) -> Void

    var body: some View {
        GeometryReader { frame in
            ScrollView {
                VStack(spacing: 26) {
                    Spacer(minLength: 24)
                    ZStack {
                        VoiceTrace().frame(height: 124)
                        Image("PaperMark").resizable().scaledToFit().frame(width: 108, height: 108)
                            .background(LinearGradient(colors: [.deepJade, Color(red: 0.11, green: 0.27, blue: 0.22)],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                                        in: .rect(cornerRadius: 27))
                            .shadow(color: .jade.opacity(0.25), radius: 18, y: 10)
                    }.accessibilityHidden(true)
                    VStack(spacing: 10) {
                        Text(tr("welcome_title")).font(.largeTitle.bold())
                        Text(tr("graph_welcome")).font(.body).foregroundStyle(.secondary)
                    }.multilineTextAlignment(.center)
                    VStack(alignment: .leading, spacing: 24) {
                        detail("text.viewfinder", "graph_title", "graph_local_hint")
                        detail("mic.fill", "permission_mic", "welcome_privacy_mic")
                        detail("waveform", "activity", "welcome_notification")
                        detail("lock.fill", "save_history", "history_brief")
                    }.padding(.vertical, 10)
                    Spacer(minLength: 8)
                    VStack(spacing: 10) {
                        Button { finish(true) } label: {
                            Label(tr("setup_service"), systemImage: "key.fill")
                                .font(.headline).frame(maxWidth: .infinity, minHeight: 40)
                        }.buttonStyle(.glassProminent).tint(.deepJade).accessibilityIdentifier("welcome.configure")
                        Button(tr("later")) { finish(false) }.frame(minHeight: 44)
                            .accessibilityIdentifier("welcome.later")
                    }
                }
                .padding(.horizontal, 28).padding(.vertical, 16).frame(maxWidth: 530)
                .frame(minHeight: frame.size.height)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background { PaperBackground() }
        .tint(.jade)
    }

    private func detail(_ symbol: String, _ title: String, _ subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol).font(.title3).foregroundStyle(Color.jade)
                .frame(width: 44, height: 44).glassEffect(in: .circle)
            VStack(alignment: .leading, spacing: 4) {
                Text(tr(title)).font(.headline)
                Text(tr(subtitle)).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct LanguagePicker: View {
    let title: String
    @Binding var selection: String
    var excluding: String?
    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(LiveTranslateConfiguration.languages, id: \.0) { code, name in
                if code != excluding { Text(name).tag(code) }
            }
        }
    }
}

struct SourcePicker: View {
    @Bindable var model: RecorderModel
    var body: some View {
        Picker(tr("audio_source"), selection: $model.options.source) {
            ForEach(AudioSource.allCases, id: \.self) { source in
                Label(source.name, systemImage: source.symbol).tag(source)
                    .disabled(source.usesSystemAudio && !model.systemAvailable)
            }
        }.disabled(model.active || model.dialogue)
    }
}

extension AudioSource {
    var name: String { tr(self == .microphone ? "audio_mode_mic" : self == .system ? "audio_mode_system" : "audio_mode_mixed") }
    var symbol: String { self == .microphone ? "mic.fill" : self == .system ? "speaker.wave.2.fill" : "waveform.and.mic" }
}
