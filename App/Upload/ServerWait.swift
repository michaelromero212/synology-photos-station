// Not built for tvOS, like the uploading it waits for. See `FileUpload`.
#if !os(tvOS)
import FrameStationKit
import Foundation

/// Waits for the NAS to answer again, once for everybody.
///
/// When it goes away, every upload in progress finds out at about the same
/// time. They all wait here on one check, a few quick looks and then one every
/// half minute (`AddRetry.pauseBetweenChecks`), rather than each asking for
/// itself.
@MainActor
final class ServerWait {
    private var waiting: Task<Void, Never>?
    private var pause: Task<Void, any Error>?

    /// Returns once `answers` says yes, or when `stop` is called.
    func untilItAnswers(_ answers: @escaping @MainActor () async -> Bool) async {
        if waiting == nil {
            waiting = Task {
                var checks = 0
                while !Task.isCancelled {
                    let seconds = AddRetry.pauseBetweenChecks(checks)
                    let pause = Task { try await Task.sleep(for: .seconds(seconds)) }
                    self.pause = pause
                    if case .success = await pause.result {
                        checks += 1
                    } else {
                        // Told that something changed, so close looks again.
                        checks = 0
                    }
                    if await answers() { break }
                }
                // Cleared here rather than by whoever waited, so the next
                // outage starts a check of its own.
                self.pause = nil
                self.waiting = nil
            }
        }
        await waiting?.value
    }

    /// Looks now instead of at the next turn: the network came back, or the app
    /// was opened.
    func checkNow() { pause?.cancel() }

    /// Lets everybody go without an answer.
    func stop() {
        waiting?.cancel()
        pause?.cancel()
    }
}

extension TransferFailure {
    /// Whose fault a failed upload was, for any error `FileUpload` throws. A
    /// refused chunk carries a bare status rather than a wrapped one.
    static func ofUpload(_ error: any Error) -> TransferFailure {
        if case UploadError.chunkRejected(let status, _) = error {
            return classify(httpStatus: status)
        }
        return classify(error)
    }

    /// Why a file couldn't be added, in words for the person who added it.
    static func reason(for error: any Error) -> String {
        if ofUpload(error) == .unreachable { return "The connection kept dropping partway." }
        switch error {
        case FrameStationClientError.http(_, nil), UploadError.chunkRejected:
            return "Your NAS didn't accept it."
        case let error as NSError where error.domain.contains("Photo"):
            // PhotoKit's own errors name a domain and a number and no more.
            return "Photos couldn't get the original. It may still be in iCloud."
        default:
            return error.localizedDescription
        }
    }
}
#endif
