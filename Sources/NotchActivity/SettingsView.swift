import SwiftUI

struct SettingsView: View {
    let model: IslandModel
    let showWelcome: () -> Void
    let previewMessage: () -> Void

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gearshape") }
            nowPlaying.tabItem { Label("Now Playing", systemImage: "music.note") }
            messages.tabItem { Label("Messages", systemImage: "message") }
            alerts.tabItem { Label("Alerts", systemImage: "bell.badge") }
        }
        .frame(width: 520, height: 600)
    }

    // MARK: Tabs

    private var general: some View {
        let s = model.settings
        return Form {
            Section {
                Toggle("Open at Login", isOn: s.launchAtLoginBinding)
                if let error = s.loginItemError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                Toggle("Open when the pointer rests on the notch", isOn: s.binding(.expandOnHover))
                Toggle("Hide while an app is full screen", isOn: s.binding(.hideInFullScreen))
                Toggle("Haptic feedback", isOn: s.binding(.haptics))
            }
            Section {
                LabeledContent("Version", value: version)
                Button("Show Welcome Again", action: showWelcome)
            }
        }
        .formStyle(.grouped)
    }

    private var nowPlaying: some View {
        let s = model.settings
        return Form {
            Section {
                Picker("Source", selection: Binding(get: { model.music.setting },
                                                    set: { model.music.setSetting($0) })) {
                    Text("Any app").tag(MusicController.Setting.automatic)
                    Text("Demo tracks").tag(MusicController.Setting.demo)
                }
                Toggle("Preview new tracks", isOn: s.binding(.trackPeek))
                Toggle("Keep paused music in the notch", isOn: s.binding(.keepPausedMusic))
                Toggle("Forget paused music after 10 minutes", isOn: s.binding(.hidePausedMusic))
                Toggle("Find album artwork online", isOn: s.binding(.onlineArtwork))
            } footer: {
                footnote(nowPlayingFootnote)
            }
        }
        .formStyle(.grouped)
    }

    private var messages: some View {
        let s = model.settings
        return Form {
            Section {
                Toggle("Show new messages in the notch", isOn: s.binding(.messages))
                if s[.messages] { accessStatus }
            } footer: {
                footnote("New texts drop down from the notch. They're read from the Messages app on this Mac, and summaries are written on this Mac by Apple Intelligence. Nothing is sent anywhere.")
            }

            Section {
                Picker("Show", selection: Binding(get: { s.messageDetail }, set: { s.messageDetail = $0 })) {
                    ForEach(MessageDetail.allCases) { detail in
                        Text(detail.label).tag(detail)
                    }
                }
                .pickerStyle(.radioGroup)
                Text(s.messageDetail.example)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if s.messageDetail == .summary, !MessageSummarizer.isAvailable {
                    Text("Apple Intelligence isn't available on this Mac right now, so the beginning of the message is shown instead.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Toggle("Show the whole message when the pointer rests on it", isOn: s.binding(.messageReveal))
                Toggle("Contact photos", isOn: s.binding(.messagePhotos))
                Picker("Stay on screen", selection: Binding(get: { s.messageSeconds }, set: { s.messageSeconds = $0 })) {
                    Text("3 seconds").tag(3.0)
                    Text("5 seconds").tag(5.0)
                    Text("8 seconds").tag(8.0)
                    Text("12 seconds").tag(12.0)
                }
                Button("Preview", action: previewMessage)
            } header: {
                Text("What the notch shows")
            }

            Section {
                Toggle("Group conversations", isOn: s.binding(.messageGroups))
                Toggle("People who aren't in your contacts", isOn: s.binding(.messageUnknown))
                Toggle("Reactions, like Loved and Liked", isOn: s.binding(.messageReactions))
                Toggle("While Messages is the active app", isOn: s.binding(.messageWhileActive))
            } header: {
                Text("Which messages")
            }
        }
        .formStyle(.grouped)
    }

    private var alerts: some View {
        let s = model.settings
        return Form {
            Section("Alerts") {
                Toggle("Charging and low battery", isOn: s.binding(.alertPower))
                Toggle("Headphones and speakers connecting", isOn: s.binding(.alertAudio))
                Toggle("Silent Mode", isOn: s.binding(.alertMute))
                Toggle("Unlocking this Mac", isOn: s.binding(.alertUnlock))
            }
            Section {
                Toggle("Show upcoming events", isOn: s.binding(.calendar))
                if s[.calendar], model.calendar.denied {
                    Text("Calendar access is turned off for NotchActivity in System Settings › Privacy & Security › Calendars.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Calendar")
            } footer: {
                footnote("Your next event appears 15 minutes before it starts, with a Join button for video calls.")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Parts

    @ViewBuilder
    private var accessStatus: some View {
        switch model.messages.access {
        case .off, .checking:
            Label("Checking access…", systemImage: "hourglass")
                .foregroundStyle(.secondary)
        case .granted:
            Label("Watching for new messages", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .needsFullDiskAccess:
            VStack(alignment: .leading, spacing: 6) {
                Text("NotchActivity needs Full Disk Access to see new messages. Turn it on for NotchActivity in Privacy & Security, then quit and reopen NotchActivity if macOS asks.")
                    .font(.callout)
                Button("Open Full Disk Access Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        case .unavailable(let why):
            Text(why).font(.callout).foregroundStyle(.secondary)
        }
        if model.messages.contactsDenied {
            Text("Names and photos need Contacts access: System Settings › Privacy & Security › Contacts.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var nowPlayingFootnote: String {
        switch model.music.backend {
        case .system:
            "Shows media from any app, including Safari and Chrome. When music is paused, the notch goes back to empty; rest the pointer on it to see the track and play it again. Covers come from the app itself or from Apple's music catalog; turn off online artwork to show the app's icon instead."
        case .scripts:
            "System-wide Now Playing isn't available on this macOS version, so NotchActivity is following Music and Spotify directly."
        }
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        return (info?["CFBundleShortVersionString"] as? String) ?? "dev"
    }
}
