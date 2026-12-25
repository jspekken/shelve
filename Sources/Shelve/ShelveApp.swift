import AppKit
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

@main
struct ShelveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("Shelve", id: "main") {
            ContentView()
                .environmentObject(model)
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    /// The window already shows downloads and copies. A loan reminder must also show while the app is active.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        notification.request.identifier.hasPrefix(Reminder.idPrefix) ? [.banner, .list] : []
    }

    /// Finder calls this when the user opens an .acsm file with the app.
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in AppModel.shared.add(urls) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        // frame(minHeight:) hides that the content is higher, and then the window cuts it off.
        ZStack(alignment: .top) {
            Color.clear.frame(height: 420)
            content
        }
        .frame(width: 440)
    }

    private var content: some View {
        VStack(spacing: 16) {
            if !model.signedIn {
                SignInForm()
            } else if model.readerURL == nil {
                // No e-reader: no status line and no drop zone. The list shows only
                // when there are books, because downloads do not wait for the e-reader.
                ConnectPrompt()
                if !model.books.isEmpty { BookList() }
            } else {
                ReaderBar()
                DropZone()
                BookList()
            }
            Spacer(minLength: 0)
            if let version = model.newVersion {
                Link("Shelve \(version) is available", destination: Updates.page)
                    .font(.callout)
            }
            Footer()
        }
        .padding(20)
    }
}

// MARK: E-reader status

private struct ReaderBar: View {
    @EnvironmentObject private var model: AppModel
    @State private var confirmAuthorize = false
    @State private var showBooks = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle()
                    .fill(Color.green)
                    .frame(width: 9, height: 9)
                Text("\(model.reader?.name ?? "E-reader") connected")
                    .font(.headline)
                if let space = model.freeSpace {
                    Text("\(Int64(space).formatted(.byteCount(style: .file))) free")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !model.readerBooks.isEmpty {
                    Button("Books (\(model.readerBooks.count))") { showBooks = true }
                        .buttonStyle(.link)
                        .help("The books that Shelve copied to this e-reader")
                        .popover(isPresented: $showBooks, arrowEdge: .bottom) { ReaderBookList() }
                }
                if model.readerURL != nil {
                    Button(model.copying ? "Copying…" : "Eject") { model.eject() }
                        .disabled(model.copying || model.authorizingReader)
                }
            }
            if let reader = model.reader, !reader.tested {
                Text("Support for this e-reader is not tested. Check on the e-reader that the book opens.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.ejectError {
                Label(error, systemImage: "xmark.octagon.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let warning = model.readerWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.authorizingReader {
                ProgressView().controlSize(.small)
            } else if model.canAuthorizeReader {
                Button("Authorize this e-reader…") { confirmAuthorize = true }
                    .disabled(model.copying)
                    .confirmationDialog("Authorize this e-reader for your Adobe ID?", isPresented: $confirmAuthorize) {
                        Button("Authorize") { model.authorizeReader() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This uses one of the e-reader registrations of your Adobe ID. This function is new and had little testing.")
                    }
            }
        }
    }
}

private struct ReaderBookList: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Copied by Shelve to this e-reader")
                .font(.headline)
            LongList(count: model.readerBooks.count) {
                ForEach(model.readerBooks.reversed()) { book in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(book.title).lineLimit(1).truncationMode(.middle)
                            if let ends = book.ends {
                                Text(book.hasEnded() ? "The loan ended" : "Ends \(ends.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(book.hasEnded() ? .orange : .secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        if book.isLoan, book.hasEnded() {
                            Button("Remove") { model.removeEndedLoan(book) }
                                .disabled(model.copying)
                                .help("Delete this book from the e-reader")
                        }
                    }
                }
            }
            if let error = model.readerBooksError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 330, alignment: .leading)
    }
}

/// Rows that scroll only when there are many.
private struct LongList<Rows: View>: View {
    let count: Int
    @ViewBuilder let rows: Rows

    var body: some View {
        if count > 8 {
            ScrollView { VStack(alignment: .leading, spacing: 10) { rows } }
                .frame(height: 320)
        } else {
            VStack(alignment: .leading, spacing: 10) { rows }
        }
    }
}

// MARK: Footer

private struct Footer: View {
    @EnvironmentObject private var model: AppModel
    @State private var showDevices = false
    @State private var showLoans = false
    @State private var showSent = false
    @State private var showSettings = false
    @State private var confirmRemove = false

    var body: some View {
        HStack {
            Button("Supported devices") { showDevices = true }
                .popover(isPresented: $showDevices, arrowEdge: .top) { SupportedDevicesList() }
            Spacer()
            if !model.sentCopies.isEmpty {
                Button("Sent books (\(model.sentCopies.count))") { showSent = true }
                    .popover(isPresented: $showSent, arrowEdge: .top) { SentList() }
                Spacer()
            }
            if !model.loans.isEmpty {
                Button("Loans (\(model.loans.count))") { showLoans = true }
                    .popover(isPresented: $showLoans, arrowEdge: .top) { LoanList() }
                Spacer()
            }
            Button("Settings") { showSettings = true }
                .popover(isPresented: $showSettings, arrowEdge: .top) {
                    SettingsList {
                        // A dialog does not show from a popover that closes, so wait one moment.
                        showSettings = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { confirmRemove = true }
                    }
                }
        }
        .buttonStyle(.link)
        .font(.callout)
        .confirmationDialog("Remove the registration from Shelve?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { model.clearRegistration() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Shelve forgets its copy of the Adobe registration and its backups of e-reader authorizations. The registration of Adobe Digital Editions on this Mac stays."
                 + (model.loans.isEmpty ? "" : " To return your loans with Shelve later, register again with the same account."))
        }
    }
}

private struct SettingsList: View {
    @EnvironmentObject private var model: AppModel
    let removeRegistration: () -> Void
    @State private var reportCopied = false

    /// A setting that needs an action, such as a question to the user.
    private func option(_ value: Bool, _ set: @escaping (Bool) async -> Void) -> Binding<Bool> {
        Binding(get: { value }, set: { new in Task { await set(new) } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Settings")
                .font(.headline)
            Toggle("Add new .acsm files from the Downloads folder", isOn: $model.watchDownloads)
            Toggle("Move an .acsm file to the Trash after its download", isOn: $model.trashACSM)
            Toggle("Eject the e-reader after the last copy", isOn: $model.autoEject)
            Toggle("Show notifications for books and for loans that end soon",
                   isOn: option(model.notifications, model.setNotifications))
            if let error = model.notificationError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Ask GitHub for a new version one time each day",
                   isOn: option(model.checkUpdates, model.setCheckUpdates))
            if model.isDefaultACSMApp {
                Label("Shelve opens .acsm files", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            } else {
                Button("Open .acsm files with Shelve") { model.makeDefaultACSMApp() }
            }
            Divider()
            HStack {
                Button(reportCopied ? "Report copied" : "Copy problem report") {
                    model.copyProblemReport()
                    reportCopied = true
                }
                .help("Copies facts about Shelve and the e-reader, without account data or book titles")
                Link("Report a problem", destination: Updates.issues)
            }
            if model.signedIn {
                Divider()
                if model.hasOldRegistration {
                    Text("This registration works until 30 June 2027. Before that date, create a ByteBooks ID, remove the registration, and sign in again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Link("Create a ByteBooks ID", destination: ByteBooks.register)
                }
                Button("Remove registration…", action: removeRegistration)
                    .disabled(!model.canRemoveRegistration)
            }
        }
        .toggleStyle(.checkbox)
        .padding(16)
        .frame(width: 330, alignment: .leading)
        .onAppear { model.refreshDefaultApp() }
    }
}

private struct SentList: View {
    @EnvironmentObject private var model: AppModel

    private var size: String {
        Int64(model.sentCopies.map(\.bytes).reduce(0, +)).formatted(.byteCount(style: .file))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Copies of sent books on this Mac")
                .font(.headline)
            LongList(count: model.sentCopies.count) {
                ForEach(model.sentCopies) { copy in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(copy.title).lineLimit(1).truncationMode(.middle)
                            if copy.isLoan {
                                Text(copy.onReader ? "Library loan" : "Library loan. Open a new .acsm file to send it again.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        if copy.onReader {
                            Text("On the e-reader").font(.caption).foregroundStyle(.secondary)
                        } else if !copy.isLoan {
                            Button("Send again") { model.sendAgain(copy) }
                        }
                    }
                }
            }
            Divider()
            HStack {
                Text(size).foregroundStyle(.secondary)
                Spacer()
                Button("Show in Finder") { model.showSent() }
                Button("Move all to Trash") { model.trashSent() }
            }
        }
        .padding(16)
        .frame(width: 360, alignment: .leading)
        .onAppear { model.refreshSent() }
    }
}

private struct LoanList: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Loans")
                .font(.headline)
            ForEach(model.loans) { loan in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(loan.title).lineLimit(1).truncationMode(.middle)
                        if let date = loan.returnBy {
                            Text("Ends \(date.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if model.returningLoan == loan.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Return") { model.returnLoan(loan) }
                            .disabled(model.returningLoan != nil)
                    }
                }
            }
            if let error = model.loanError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 330, alignment: .leading)
    }
}

private struct SupportedDevicesList: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Supported devices")
                .font(.headline)
            ForEach(SupportedDevice.all) { device in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: device.tested ? "checkmark.circle" : "questionmark.circle")
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(device.name)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(device.tested ? device.note : "Untested. \(device.note)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            Text("The e-reader must show as a USB disk on the Mac, and it must have an authorization for the same Adobe ID as this Mac. Kindle and e-readers that connect with MTP do not work.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
    }
}

// MARK: E-reader not connected

private struct ConnectPrompt: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 18) {
            PlugAnimation()
            if model.canDisconnect {
                Label("You can disconnect the e-reader", systemImage: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
            } else {
                Text("Connect your e-reader to add books")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A USB plug that goes into an e-reader, in a loop.
private struct PlugAnimation: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let cycle = 3.6 // seconds

    var body: some View {
        if reduceMotion {
            drawing(insert: 0, glow: 0)
        } else {
            TimelineView(.animation) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: cycle) / cycle
                drawing(insert: Self.insert(at: t), glow: Self.glow(at: t))
            }
        }
    }

    // The loop: rest, plug in, hold while the page lights up, plug out.
    private static func insert(at t: Double) -> Double {
        switch t {
        case ..<0.12: return 0
        case ..<0.38: return smooth((t - 0.12) / 0.26)
        case ..<0.80: return 1
        default: return 1 - smooth((t - 0.80) / 0.20)
        }
    }

    private static func glow(at t: Double) -> Double {
        switch t {
        case ..<0.38: return 0
        case ..<0.46: return (t - 0.38) / 0.08
        case ..<0.76: return 1
        case ..<0.82: return 1 - (t - 0.76) / 0.06
        default: return 0
        }
    }

    private static func smooth(_ x: Double) -> Double {
        let c = min(max(x, 0), 1)
        return c * c * (3 - 2 * c)
    }

    private func drawing(insert: Double, glow: Double) -> some View {
        let readerHeight: CGFloat = 112
        let travel: CGFloat = 22
        let tipHeight: CGFloat = 9
        // At insert = 1 the tip is fully behind the lower edge of the reader.
        let plugY = readerHeight - tipHeight + travel * (1 - insert)

        return ZStack(alignment: .top) {
            // Plug and cable. They are behind the reader, so the tip goes "into" it.
            VStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 1.5)
                    .frame(width: 12, height: tipHeight)
                RoundedRectangle(cornerRadius: 4)
                    .frame(width: 22, height: 17)
                Rectangle()
                    .frame(width: 4, height: 80)
            }
            .foregroundStyle(.secondary)
            .offset(y: plugY)

            // E-reader.
            RoundedRectangle(cornerRadius: 11)
                .fill(Color(nsColor: .windowBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 11)
                        .strokeBorder(.secondary, lineWidth: 3)
                )
                .overlay(alignment: .top) {
                    // The page. The text lines light up when the plug is in.
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach([44, 50, 38, 48, 30], id: \.self) { width in
                            Capsule()
                                .fill(Color.secondary.opacity(0.35 * (1 - glow)))
                                .overlay(Capsule().fill(Color.accentColor.opacity(glow)))
                                .frame(width: CGFloat(width), height: 4)
                        }
                    }
                    .frame(width: 62, height: 78, alignment: .topLeading)
                    .padding(.top, 16)
                }
                .frame(width: 84, height: readerHeight)
        }
        .frame(width: 140, height: 176, alignment: .top)
        .clipped()
        .accessibilityHidden(true)
    }
}

// MARK: Drop zone

private struct DropZone: View {
    @EnvironmentObject private var model: AppModel
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 34))
                .foregroundStyle(targeted ? Color.accentColor : .secondary)
            Text("Drop books here")
                .font(.title3)
            Text(".acsm, .epub or .pdf")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Choose files…") { choose() }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 150)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [7]))
                .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.5))
        )
        .dropDestination(for: URL.self) { urls, _ in
            model.add(urls)
            return urls.contains { AppModel.bookExtensions.contains($0.pathExtension.lowercased()) }
        } isTargeted: { targeted = $0 }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.allowedContentTypes = AppModel.bookExtensions.compactMap { UTType(filenameExtension: $0) }
        if panel.runModal() == .OK {
            model.add(panel.urls)
        }
    }
}

// MARK: Book list

private struct BookList: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.books.isEmpty {
            Spacer(minLength: 0)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(model.books) { book in
                        BookRow(book: book)
                        Divider()
                    }
                }
            }
            .frame(minHeight: 140, maxHeight: 320)
        }
    }
}

private struct BookRow: View {
    @EnvironmentObject private var model: AppModel
    let book: Book

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            icon.frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(book.title).lineLimit(1).truncationMode(.middle)
                Text(status)
                    .font(.caption)
                    .foregroundStyle(isFailure ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if book.canRetry {
                Button("Retry") { model.retry(book) }
            }
            if book.state == .downloading {
                Button("Cancel") { model.cancelDownload() }
            } else {
                Button { model.remove(book) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .disabled(model.copyingBook == book.id)
                    .help(removeHelp)
                    .accessibilityLabel(removeHelp)
            }
        }
        .padding(.vertical, 7)
    }

    private var removeHelp: String {
        switch book.state {
        case .onReader: return "Remove from this list. The book stays on the e-reader."
        default: return book.file == nil ? "Remove from this list" : "Move this book to the Trash"
        }
    }

    private var isFailure: Bool {
        if case .failed = book.state { return true }
        return false
    }

    @ViewBuilder private var icon: some View {
        switch book.state {
        case .queued:
            Image(systemName: "clock").foregroundStyle(.secondary)
        case .downloading:
            ProgressView().controlSize(.small)
        case .waitingForReader:
            Image(systemName: "cable.connector").foregroundStyle(.orange)
        case .onReader:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    private var status: String {
        switch book.state {
        case .queued: return "In the queue"
        case .downloading: return "Downloading…"
        case .waitingForReader: return model.readerURL == nil ? "Waits for your e-reader" : "Waiting to copy…"
        case .onReader: return "On the e-reader"
        case .failed(let message): return message
        }
    }
}

// MARK: Sign in

private struct SignInForm: View {
    @EnvironmentObject private var model: AppModel
    @State private var email = ""
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.canUseADERegistration {
                Text("Use the registration of this Mac")
                    .font(.title3)
                Text("Adobe Digital Editions registered this Mac already. The app can use that registration until 30 June 2027. macOS asks for your login password one time.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Use the Adobe Digital Editions registration") { model.useADERegistration() }
                    .disabled(model.signingIn)
                Divider().padding(.vertical, 6)
            }
            HStack(alignment: .firstTextBaseline) {
                Text(model.canUseADERegistration ? "Or sign in with your ByteBooks ID" : "Sign in with your ByteBooks ID")
                    .font(.title3)
                Spacer(minLength: 0)
                Link("Create one", destination: ByteBooks.register)
                    .font(.callout)
                    .help("Opens the page of ByteBooks where you create a free ByteBooks ID")
            }
            Text("This replaces the Adobe ID. If you have an Adobe ID, create the ByteBooks ID with the same email address, and select that you already have an Adobe account. If you do not, your e-reader does not match. Shelve does not keep the password.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("ByteBooks ID (email)", text: $email)
                .textContentType(.username)
            SecureField("Password", text: $password)
                .textContentType(.password)
                .onSubmit(submit)
            if let error = model.signInError {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Button("Sign in", action: submit)
                    .disabled(email.isEmpty || password.isEmpty || model.signingIn)
                if model.signingIn {
                    ProgressView().controlSize(.small)
                }
            }
            Spacer(minLength: 0)
        }
        .textFieldStyle(.roundedBorder)
    }

    private func submit() {
        guard !email.isEmpty, !password.isEmpty else { return }
        model.signIn(email: email, password: password)
        password = ""
    }
}
