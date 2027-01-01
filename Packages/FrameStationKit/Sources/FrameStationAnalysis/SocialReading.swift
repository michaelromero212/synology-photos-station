import Foundation
import SocialPosts
import Vision

@available(iOS 18.0, macOS 15.0, tvOS 18.0, *)
extension PhotoAnalyzer {
    public static let socialReadingVersion = 1

    // The rules are in a module of their own because the NAS uses them too.
    public typealias Platform = SocialPost.Platform
    public typealias SocialResult = SocialPost.Result
    typealias Line = SocialPost.Line

    private enum ReadError: Error { case unavailable }

    public func readSocial(imageData: Data) async throws -> SocialResult {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [Locale.Language(identifier: "en-US")]
        do {
            let observations = try await ImageRequestHandler(imageData).perform(prepared(request))
            return Self.social(in: observations.compactMap { observation in
                guard let text = observation.topCandidates(1).first?.string else { return nil }
                return Line(text: text, box: observation.boundingBox.cgRect)
            })
        } catch {
            // Even the error crossing this boundary has no room for text.
            throw ReadError.unavailable
        }
    }

    static func social(in lines: [Line]) -> SocialResult {
        SocialPost.find(in: lines)
    }
}
