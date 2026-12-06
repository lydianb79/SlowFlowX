import SwiftUI
import AppKit

struct ImportBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme
    @FocusState private var focused: Bool
    /// Stacked layout for the sidebar.
    var compact = false

    var body: some View {
        Group {
            if compact { compactBody } else { wideBody }
        }
        .padding(.horizontal, compact ? 10 : 14)
        .padding(.vertical, compact ? 9 : 10)
        .background(
            RoundedRectangle(cornerRadius: compact ? 11 : 14, style: .continuous).fill(theme.surfaceColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: compact ? 11 : 14, style: .continuous)
                .strokeBorder(focused ? theme.accentColor.opacity(0.7) : theme.borderColor, lineWidth: focused ? 1.5 : 1)
        )
        .animation(.easeOut(duration: 0.15), value: focused)
    }

    private var wideBody: some View {
        HStack(spacing: 12) {
            Image(systemName: "link")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.accentColor)
            if let activity = model.activity {
                activityView(activity)
                cancelButton
            } else {
                urlField("Paste a YouTube link to download, analyse and practise…")
                pasteButton(label: true)
                analyzeButton
            }
        }
    }

    private var compactBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let activity = model.activity {
                activityView(activity)
                HStack { Spacer(); cancelButton }
            } else {
                HStack(spacing: 7) {
                    Image(systemName: "link")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(theme.accentColor)
                    urlField("Paste a YouTube link…")
                }
                HStack(spacing: 6) {
                    pasteButton(label: false)
                    analyzeButton.frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func urlField(_ prompt: String) -> some View {
        @Bindable var model = model
        return TextField(prompt, text: $model.urlText)
            .textFieldStyle(.plain)
            .font(.system(size: compact ? 12.5 : 13.5))
            .focused($focused)
            .onSubmit { model.importFromURL() }
    }

    private func pasteButton(label: Bool) -> some View {
        Button {
            if let s = NSPasteboard.general.string(forType: .string) {
                model.urlText = s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } label: {
            if label { Label("Paste", systemImage: "doc.on.clipboard") } else { Image(systemName: "doc.on.clipboard") }
        }
        .buttonStyle(GhostButtonStyle())
        .help("Paste the link from the clipboard")
    }

    private var analyzeButton: some View {
        Button {
            model.importFromURL()
        } label: {
            Label("Analyze", systemImage: "waveform.badge.magnifyingglass")
                .frame(maxWidth: compact ? .infinity : nil)
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(model.urlText.trimmingCharacters(in: .whitespaces).isEmpty)
    }

    private var cancelButton: some View {
        Button("Cancel") { model.cancelImport() }
            .buttonStyle(GhostButtonStyle())
    }

    private func activityView(_ activity: Activity) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(activity.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(theme.textColor)
                    .lineLimit(1)
                if !compact {
                    Text(activity.detail)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.subtextColor)
                        .lineLimit(1)
                }
                Spacer()
                if let p = activity.progress {
                    Text("\(Int(p * 100))%")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.subtextColor)
                }
            }
            if compact {
                Text(activity.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.subtextColor)
                    .lineLimit(2)
            }
            if let p = activity.progress {
                ProgressView(value: p).progressViewStyle(.linear)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        }
    }
}

struct EmptyStateView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                Spacer(minLength: 30)
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 128, height: 128)
                    .shadow(color: theme.accentColor.opacity(0.35), radius: 30, y: 10)

                VStack(spacing: 8) {
                    Text("Learn any song at your own pace")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .foregroundStyle(theme.textColor)
                    Text("Paste a YouTube link in the sidebar. SlowFlowX downloads the audio, detects the chords on the GPU,\nfinds synced lyrics and lets you slow it down without changing the pitch.")
                        .font(.system(size: 14))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(theme.subtextColor)
                }

                HStack(spacing: 14) {
                    FeatureTile(icon: "pianokeys", title: "Chord detection",
                                text: "Metal-accelerated chromagram + HMM decoding, key and tempo.")
                    FeatureTile(icon: "text.quote", title: "Synced lyrics",
                                text: "Time-synced lyrics with chords above each line.")
                    FeatureTile(icon: "tortoise", title: "Slow down",
                                text: "25 – 200 % speed with pitch preserved, transpose and A–B loops.")
                }
                .frame(maxWidth: 820)

                ToolsStatusCard()
                    .frame(maxWidth: 820)
                Spacer(minLength: 20)
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct FeatureTile: View {
    @Environment(\.appTheme) private var theme
    let icon: String
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(theme.accentGradient)
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 10).fill(theme.accentColor.opacity(0.12)))
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.textColor)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(theme.subtextColor)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

struct ToolsStatusCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.appTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Requirements", icon: "wrench.and.screwdriver") {
                Button("Re-check") { model.refreshTools(recheckDemucs: true) }
                    .buttonStyle(GhostButtonStyle())
            }
            row(name: "yt-dlp", detail: "downloads audio from YouTube (required)", path: model.tools.ytdlp)
            row(name: "ffmpeg", detail: "converts any stream to M4A (recommended)", path: model.tools.ffmpeg)
            row(name: "demucs", detail: model.tools.demucsBroken ? "installed but NOT working — repair below"
                : (model.tools.demucsChecking ? "checking…" : "AI stem separation (optional, recommended)"),
                path: model.tools.demucsReady || model.tools.demucsChecking ? model.tools.demucs : nil)
            if let problem = model.tools.demucsProblem, model.tools.demucsBroken {
                Text(problem)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
            if !model.tools.demucsReady && !model.tools.demucsChecking {
                HStack {
                    Text(model.tools.demucsBroken ? "Demucs needs repairing. SlowFlowX can fix it for you."
                         : "Demucs gives clean AI stems. SlowFlowX can install it for you.")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textColor)
                    Spacer()
                    Button {
                        model.showDemucsInstaller = true
                    } label: {
                        Label(model.demucsInstalling ? "Installing…" : (model.tools.demucsBroken ? "Repair Demucs…" : "Install Demucs…"),
                              systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(PrimaryButtonStyle())
                }
                HStack {
                    Text(StemSeparator.installCommand)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.textColor)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(StemSeparator.installCommand, forType: .string)
                    }
                    .buttonStyle(GhostButtonStyle())
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(theme.elevatedColor))
            }
            if model.tools.ytdlp == nil || model.tools.ffmpeg == nil {
                HStack {
                    Text("brew install yt-dlp ffmpeg")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.textColor)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("brew install yt-dlp ffmpeg", forType: .string)
                    }
                    .buttonStyle(GhostButtonStyle())
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(theme.elevatedColor))
            }
        }
        .card()
    }

    private func row(name: String, detail: String, path: URL?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: path == nil ? "xmark.circle.fill" : "checkmark.circle.fill")
                .foregroundStyle(path == nil ? Color.orange : Color.green)
            Text(name)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.textColor)
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(theme.subtextColor)
            Spacer()
            Text(path?.path ?? "not found")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.subtextColor)
                .lineLimit(1)
        }
    }
}
