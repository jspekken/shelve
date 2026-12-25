import Foundation

/// Runs the bundled libgourou command-line tools.
enum Tool {
    /// The type of `run`. Tests use a stand-in for the bundled tools.
    typealias Runner = @Sendable (_ name: String, _ arguments: [String], _ stdin: String?) async -> (status: Int32, output: String)

    static func url(_ name: String) -> URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)")
    }

    /// Stops the process of a canceled task. The lock is necessary because the
    /// cancel can arrive on another thread, also before the process starts.
    private final class Canceller: @unchecked Sendable {
        private let lock = NSLock()
        private var canceled = false
        private var process: Process?

        func start(_ process: Process) throws {
            lock.lock()
            defer { lock.unlock() }
            guard !canceled else { throw CancellationError() }
            try process.run()
            self.process = process
        }

        func cancel() {
            lock.lock()
            defer { lock.unlock() }
            canceled = true
            if let process, process.isRunning { process.terminate() }
        }
    }

    static func run(_ name: String, _ arguments: [String], stdin: String? = nil) async -> (status: Int32, output: String) {
        await run(url(name), arguments, stdin: stdin)
    }

    /// Returns the exit status and the combined stdout and stderr text.
    static func run(_ executable: URL, _ arguments: [String], stdin: String? = nil) async -> (status: Int32, output: String) {
        let canceller = Canceller()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process()
                    process.executableURL = executable
                    process.arguments = arguments

                    let output = Pipe()
                    let input = Pipe()
                    process.standardOutput = output
                    process.standardError = output
                    process.standardInput = input

                    do {
                        try canceller.start(process)
                    } catch {
                        continuation.resume(returning: (-1, error.localizedDescription))
                        return
                    }

                    if let stdin, let data = stdin.data(using: .utf8) {
                        input.fileHandleForWriting.write(data)
                    }
                    try? input.fileHandleForWriting.close()

                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    continuation.resume(returning: (process.terminationStatus, String(decoding: data, as: UTF8.self)))
                }
            }
        } onCancel: {
            canceller.cancel()
        }
    }

    /// True if the same .acsm file can never work in a later try.
    static func isPermanent(_ output: String) -> Bool {
        ["E_LIC_ALREADY_FULFILLED_BY_ANOTHER_USER", "E_ADEPT_REQUEST_EXPIRED", "E_LIC_ALREADY_RETURNED"]
            .contains { output.contains($0) }
    }

    /// Changes the raw tool output into one short sentence for the user.
    static func friendlyError(_ output: String) -> String {
        let known: [(String, String)] = [
            ("E_LIC_ALREADY_FULFILLED_BY_ANOTHER_USER", "Another Adobe ID already downloaded this book."),
            ("E_ADEPT_REQUEST_EXPIRED", "The download link expired. Download the .acsm file again from the shop."),
            ("E_LIC_ALREADY_RETURNED", "This loan was already returned."),
            ("E_AUTH_FAILED", "The ByteBooks ID or the password is not correct."),
            ("E_AUTH_BAD_DEVICE_KEY_OR_PKCS12", "The ByteBooks ID or the password is not correct."),
            ("E_ADEPT_RESET_PW_REQUIRED", "An Adobe ID does not work any more. Create a ByteBooks ID with the same email address, and sign in with that."),
            ("E_ADEPT_INVALID_CERTIFICATE", "The library refused the registration of this Mac. Remove the registration in \"Settings\", and sign in with a ByteBooks ID."),
            ("E_TOO_MANY_ACTIVATIONS", "This Adobe ID has too many registered computers."),
            ("E_ACT_TOO_MANY_ACTIVATIONS", "This Adobe ID has too many registered computers."),
            ("Could not resolve host", "No internet connection."),
            ("Timeout was reached", "The server did not answer. Try again."),
            ("E_SHELVE_READER_ALREADY_AUTHORIZED", "This e-reader already has an Adobe authorization."),
            ("E_SHELVE_READER_NO_ADOBE_KEYS", "Your account has no keys that this e-reader knows."),
            ("E_SHELVE_READER_DEVICE_FILE", "The device file on the e-reader is not readable."),
            ("E_SHELVE_READER_WRITE", "The app cannot write to the e-reader."),
            ("E_SHELVE_UNEXPECTED_REPLY", "The Adobe server sent an unknown answer."),
        ]
        for (code, text) in known where output.contains(code) {
            return text
        }
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.last ?? "Unknown error."
    }
}
