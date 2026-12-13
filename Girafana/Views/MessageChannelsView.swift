import SwiftUI

/// Settings rows for message channels: one per channel, each opening `MessageChannelView`, and a
/// button that makes a new one.
struct MessageChannelsSection: View {
    @State private var isNaming = false
    @State private var newName = ""
    @State private var isCreating = false
    @State private var error: String?
    @State private var created: CreatedChannel?

    private struct CreatedChannel: Identifiable, Hashable {
        let id: UUID
    }

    private var relay: PushRelayManager { PushRelayManager.shared }

    var body: some View {
        Section {
            ForEach(relay.channels) { channel in
                NavigationLink {
                    MessageChannelView(channelID: channel.id)
                } label: {
                    LabeledContent {
                        if channel.webhook.lost == true {
                            Text(Copy.newURLNeeded)
                        }
                    } label: {
                        Label(channel.name, systemImage: "text.bubble")
                    }
                }
            }
            Button {
                newName = ""
                isNaming = true
            } label: {
                HStack {
                    Label(Copy.newChannel, systemImage: "plus")
                    if isCreating {
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(isCreating)
            if let error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        } header: {
            Text(Copy.sectionHeader)
        } footer: {
            Text(Copy.sectionFooter)
        }
        .alert(Copy.newChannelTitle, isPresented: $isNaming) {
            TextField(Copy.namePlaceholder, text: $newName)
            Button(Copy.create) {
                Task { await create() }
            }
            Button(Copy.cancel, role: .cancel) {}
        } message: {
            Text(Copy.newChannelMessage)
        }
        // A sheet, not a navigation destination: those are ignored inside a Form's sections.
        .sheet(item: $created) { channel in
            NavigationStack {
                MessageChannelView(channelID: channel.id)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(Copy.done) { created = nil }
                        }
                    }
            }
        }
    }

    private func create() async {
        error = nil
        isCreating = true
        defer { isCreating = false }
        do {
            let id = try await relay.createChannel(named: newName)
            created = CreatedChannel(id: id)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// One message channel: its webhook URL, how to post to it, a test push, and renaming or
/// deleting it.
struct MessageChannelView: View {
    let channelID: UUID

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var feedback: String?
    @State private var feedbackIsError = false
    @State private var isSendingTest = false
    @State private var isWorking = false
    @State private var confirmDelete = false

    private var relay: PushRelayManager { PushRelayManager.shared }
    private var channel: MessageChannel? { relay.channels.first { $0.id == channelID } }

    var body: some View {
        Form {
            Section {
                TextField(Copy.namePlaceholder, text: $name)
                    .onSubmit(rename)
            } header: {
                Text(Copy.nameHeader)
            } footer: {
                Text(Copy.nameFooter)
            }

            if let channel {
                if channel.webhook.lost == true {
                    Section {
                        Text(Copy.lost)
                            .font(.footnote)
                        Button {
                            Task { await renew() }
                        } label: {
                            Label(Copy.getNewURL, systemImage: "arrow.clockwise")
                        }
                        .disabled(isWorking)
                    }
                } else {
                    webhookSection(url: channel.webhook.url)
                    commandSection(command: Self.curlCommand(url: channel.webhook.url))
                    statusSection
                }

                Section {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label(Copy.deleteChannel, systemImage: "trash")
                    }
                    .disabled(isWorking)
                }
            }

            if let feedback {
                Section {
                    Text(feedback)
                        .font(.footnote)
                        .foregroundStyle(feedbackIsError ? .red : SemanticColor.green.swiftUIColor)
                }
            }
        }
        .girafanaGroupedFormStyle()
        .navigationTitle(channel?.name ?? Copy.sectionHeader)
        .girafanaInlineTitle()
        .task {
            name = channel?.name ?? ""
            await relay.refresh()
            if name.isEmpty { name = channel?.name ?? "" }
        }
        .onDisappear(perform: rename)
        .confirmationDialog(Copy.deleteQuestion, isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(Copy.deleteChannel, role: .destructive) {
                Task { await delete() }
            }
            Button(Copy.cancel, role: .cancel) {}
        } message: {
            Text(Copy.deleteMessage)
        }
    }

    // MARK: Sections

    private func webhookSection(url: String) -> some View {
        Section {
            Text(url)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(nil)
            Button {
                GirafanaClipboard.copy(url)
                show(Copy.urlCopied)
            } label: {
                Label(Copy.copyURL, systemImage: "doc.on.doc")
            }
        } header: {
            Text(Copy.urlHeader)
        } footer: {
            Text(Copy.urlFooter)
        }
    }

    private func commandSection(command: String) -> some View {
        Section {
            Text(command)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            Button {
                GirafanaClipboard.copy(command)
                show(Copy.commandCopied)
            } label: {
                Label(Copy.copyCommand, systemImage: "doc.on.doc")
            }
        } header: {
            Text(Copy.commandHeader)
        } footer: {
            Text(Copy.commandFooter)
        }
    }

    private var statusSection: some View {
        let subscription = relay.subscriptions[channelID]
        return Section {
            LabeledContent(Copy.lastMessage) {
                if let last = subscription?.lastAlertAt {
                    Text(last.formatted(date: .abbreviated, time: .shortened))
                } else {
                    Text(Copy.noneYet)
                }
            }
            if let devices = subscription?.devices {
                LabeledContent(Copy.devices, value: "\(devices)")
            }
            Button {
                Task { await sendTest() }
            } label: {
                Label(Copy.sendTest, systemImage: "paperplane")
            }
            .disabled(isSendingTest)
        } header: {
            Text(Copy.statusHeader)
        }
    }

    // MARK: Actions

    private func rename() {
        guard channel != nil else { return }
        relay.renameChannel(channelID, to: name)
        name = channel?.name ?? name
    }

    private func renew() async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await relay.renewChannel(channelID)
            show(Copy.renewed)
        } catch {
            show(error.localizedDescription, isError: true)
        }
    }

    private func delete() async {
        isWorking = true
        defer { isWorking = false }
        await relay.deleteChannel(channelID)
        dismiss()
    }

    private func sendTest() async {
        isSendingTest = true
        defer { isSendingTest = false }
        do {
            try await relay.sendTest(for: channelID, critical: false)
            show(Copy.testSent)
        } catch {
            show(error.localizedDescription, isError: true)
        }
    }

    private func show(_ message: String, isError: Bool = false) {
        feedback = message
        feedbackIsError = isError
    }

    /// A message posted the way ntfy takes one, ready to paste into a terminal.
    static func curlCommand(url: String) -> String {
        "curl -H \"Title: Backup complete\" \\\n  -d \"All 12 jobs succeeded.\" \\\n  \(url)"
    }
}

/// The text on the message channel screens.
private enum Copy {
    static let sectionHeader = "Message Channels"
    static let sectionFooter = "Send notifications from your scripts and services to all your devices. Anything that already posts to ntfy works here. Just change the URL."
    static let newChannel = "New Channel…"
    static let newChannelTitle = "New Channel"
    static let newChannelMessage = "The name appears on each notification from this channel."
    static let namePlaceholder = "Channel Name"
    static let create = "Create"
    static let cancel = "Cancel"
    static let done = "Done"
    static let newURLNeeded = "New URL Needed"

    static let nameHeader = "Name"
    static let nameFooter = "The name appears on each notification from this channel and syncs to all your devices."
    static let lost = "This channel's URL no longer works. Get a new URL and update your scripts and services."
    static let getNewURL = "Get New URL"
    static let renewed = "This channel has a new URL. Update your scripts and services."

    static let urlHeader = "Channel URL"
    static let urlFooter = "Anyone with this URL can send notifications to your devices. Treat it like a password."
    static let copyURL = "Copy Channel URL"
    static let urlCopied = "URL copied."

    static let commandHeader = "Send a Message"
    static let commandFooter = "The -d text is the message. Title is optional. Add -H \"Priority: high\" to break through Focus, or -H \"Priority: low\" for no sound."
    static let copyCommand = "Copy Command"
    static let commandCopied = "Command copied."

    static let statusHeader = "Status"
    static let lastMessage = "Last Message"
    static let noneYet = "None Yet"
    static let devices = "Devices"
    static let sendTest = "Send Test Push"
    static let testSent = "Sent! It should arrive in a few seconds. If Focus is on, check Notification Center."

    static let deleteChannel = "Delete Channel"
    static let deleteQuestion = "Delete This Channel?"
    static let deleteMessage = "This channel's URL will stop working, and your devices will no longer receive its messages."
}
