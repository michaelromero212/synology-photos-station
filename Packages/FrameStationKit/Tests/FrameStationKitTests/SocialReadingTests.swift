import CoreGraphics
import CoreText
import Foundation
@testable import FrameStationAnalysis
import FrameStationAPI
import ImageIO
import UniformTypeIdentifiers
import XCTest

@available(iOS 18.0, macOS 15.0, tvOS 18.0, *)
final class SocialReadingTests: XCTestCase {
    private typealias Platform = PhotoAnalyzer.Platform
    private typealias Result = PhotoAnalyzer.SocialResult

    func testPlatformIDs() {
        XCTAssertEqual(Set(Platform.allCases.map(\.rawValue)), Set(SocialPlatform.allCases.map(\.rawValue)))
        XCTAssertEqual(PhotoAnalyzer.socialReadingVersion, 1)
    }

    // First row at the top. A slash between spaces separates boxes Vision
    // returned individually, sometimes in the wrong order.
    private func read(_ rows: [String]) -> Result {
        var lines: [PhotoAnalyzer.Line] = []
        for (i, row) in rows.enumerated() {
            let y = 0.9 - 0.82 * Double(i) / Double(max(1, rows.count - 1))
            for (j, word) in row.components(separatedBy: " / ").enumerated() {
                lines.append(.init(text: word, box: CGRect(x: Double(j) * 0.23, y: y, width: 0.2, height: 0.03)))
            }
        }
        return PhotoAnalyzer.social(in: lines.reversed())
    }

    func testPostLayouts() {
        let examples: [(Platform, [String])] = [
            (.x, ["@opalpond", "7:42 PM • Dec 3, 2026", "1.2M Views"]),
            (.x, ["1,204 Reposts / 42 Quotes", "3M Likes / 70 Bookmarks"]),
            (.x, ["Post", "@pinejet", "Post your reply"]),
            (.instagram, ["Liked by glassfin and others", "View all 48 comments", "Add a comment…"]),
            (.instagram, ["Reels", "mintpond · Original audio"]),
            (.instagram, ["Your story / 4h", "Activity / Highlight"]),
            (.facebook, ["43 comments / 5 shares", "Like / Comment / Share"]),
            (.facebook, ["Most relevant", "A sunny day", "Write a comment…"]),
            (.linkedin, ["Cloud Finch • 2nd", "Like / Comment / Repost / Send"]),
            (.linkedin, ["1,204 reactions", "Like Comment Repost Send"]),
            (.linkedin, ["Sky Reed · 3rd", "26 reactions", "12 comments", "Home My Network Post Notifications Jobs"]),
            (.tiktok, ["Following | For You", "@brightlime", "Home Friends Inbox Profile"]),
            (.tiktok, ["original sound - Cloud Finch", "Add comment"]),
            (.reddit, ["r/quietkites", "1.2K votes"]),
            (.reddit, ["r/lanternfish · Join", "1,204 Comments / Share"]),
            (.threads, ["Thread", "14 likes / 6 replies", "Reply to thread"]),
            (.youtube, ["Shorts", "@softmoon / Subscribe", "Remix"]),
            (.youtube, ["3M views", "1.2K subscribers / Subscribe"]),
            (.snapchat, ["Spotlight", "More Snaps"]),
            (.pinterest, ["Visit site / Save", "Related pins"]),
            (.bluesky, ["@sunray.bsky.social", "3 reposts / 18 likes"]),
        ]
        for (platform, rows) in examples {
            XCTAssertEqual(read(rows), .post(platform), platform.rawValue)
        }
    }

    func testWeakOrMisplacedSigns() {
        for name in Platform.allCases {
            XCTAssertEqual(read([name.rawValue, "@mosspond", "Like", "Share"]), .notSocial)
        }
        XCTAssertEqual(read([]), .notSocial)
        XCTAssertEqual(read(["Like", "Comment", "Share", "54 comments"]), .notSocial)
        XCTAssertEqual(read(["@mosspond", "Following | For You"]), .notSocial)
        XCTAssertEqual(read(["Reels", "Add a comment", "Notes", "About"]), .notSocial)
        XCTAssertEqual(read(["Like / Comment / Share"]), .unsure)
        XCTAssertEqual(read(["View all 48 comments"]), .unsure)
        XCTAssertEqual(read(["Add a comment", "Share"]), .notSocial)
    }

    func testPrivateAndUnrelatedScreensWinEvenOverAQuotedPost() {
        let screens = [
            "Messages", "iMessage", "WhatsApp", "Instagram · Active now", "X · Direct Messages",
            "Facebook Messenger", "Snapchat · Send a chat", "LinkedIn · Write a message",
            "Delivered", "Seen 4:30 PM", "Notifications", "Notification Center", "Swipe up to open",
            "Inbox", "From: Instagram", "Subject: New likes on X", "Unsubscribe",
            "Available balance", "Payment details", "Transfer", "Medical records", "Test results",
            "Receipt", "Your orders", "Order details", "Maps", "Directions", "Calendar", "All-day",
            "Photos", "Albums", "Files", "iCloud Drive", "Sign in to X", "Verification code",
            "Instagram Settings", "Accounts Center", "App Store", "In-App Purchases", "Ratings & Reviews",
            "Share on Facebook / X", "Related articles", "Now Playing", "Podcasts", "Playlist",
            "Game Over", "Level 42", "High score", "Home Screen", "App Library", "Weather / Mail / Music",
        ]
        for screen in screens {
            XCTAssertEqual(read([screen, "Like / Share"]), .notSocial, screen)
            XCTAssertEqual(read([screen, "@opalpond", "Post your reply"]), .notSocial, screen)
        }
    }

    // MARK: - Whole screens

    // Rows spread over a whole screen, with " | " between boxes. What the
    // posts say is full of words private screens use, and the private
    // screens carry whole posts: only the furniture tells them apart.
    private func screen(_ rows: [String]) -> [PhotoAnalyzer.Line] {
        rows.enumerated().flatMap { i, row -> [PhotoAnalyzer.Line] in
            let y = 0.95 - 0.91 * Double(i) / Double(max(1, rows.count - 1))
            let boxes = row.components(separatedBy: " | ")
            let width = 0.9 / Double(boxes.count)
            return boxes.enumerated().map { j, text in
                .init(text: text, box: CGRect(x: 0.05 + width * Double(j), y: y - 0.008, width: width * 0.9, height: 0.016))
            }
        }
    }

    private let xf = [
        "7:42 PM · Dec 3, 2026 · 1.2M Views", "1,204 Reposts | 310 Quotes | 18.4K Likes", "Post your reply",
    ]
    private func x(_ said: String) -> [String] { ["Post", "Sample Person", "@sampleperson", said] + xf }
    private func ig(_ said: String, _ bar: String? = nil) -> [String] {
        ["Instagram", "sample.kitchen | Follow", "Liked by robin and 2,431 others", said,
         "View all 48 comments", "Add a comment..."] + (bar.map { [$0] } ?? [])
    }
    private func fb(_ said: String, _ bar: String) -> [String] {
        ["facebook", "Sample Group", "Jamie Sample · 3h", said, "214 | 38 comments | 12 shares",
         "Like | Comment | Share", "Most relevant", bar]
    }
    private func li(_ said: String, _ bar: String) -> [String] {
        ["Search", "Alex Sample · 2nd", "Product Lead at Sample Co", said,
         "1,204 reactions | 88 comments | 14 reposts", "Like | Comment | Repost | Send", bar]
    }
    private func rd(_ said: String, _ bar: String) -> [String] {
        ["r/funny", "u/sample_user · 5h", said, "12.4K | 1.1K comments | Share", "Join the conversation", bar]
    }
    private func tt(_ said: String, _ bar: String) -> [String] {
        ["Following | For You", "@samplecook", said, "original sound - samplecook", bar]
    }

    func testWhatAPostSaysNeverRulesItOut() {
        let posts: [(String, Platform, [String])] = [
            ("x bank", .x, x("I opened my bank app and it asked if I was okay")),
            ("x messages", .x, x("My mom sends 14 messages and then calls anyway")),
            ("x order", .x, x("Waiter took my order and said good luck")),
            ("x drive", .x, x("A four hour drive with a toddler is a hostage event")),
            ("x sleep", .x, x("My health is fine but my sleep playlist is not")),
            ("x total", .x, x("In total I have slept 3 hours")),
            ("x plain", .x, x("My dog learned to open the fridge")),
            ("x password", .x, x("My password is so secure even I can't get in")),
            ("ig recipe", .instagram, ig("Total time 30 minutes. Save this for your next event")),
            ("ig email in bio text", .instagram, ig("Orders open Friday! DM me to order")),
            ("ig plain", .instagram, ig("Sunday pancakes")),
            ("fb plain+bar", .facebook, fb("Lost cat found","Home | Reels | Friends | Marketplace | Notifications | Menu")),
            ("fb event", .facebook, fb("Come to our event Saturday","Home | Video | Friends | Marketplace | Profile")),
            ("li plain+bar", .linkedin, li("I am humbled to announce","Home | Video | My Network | Notifications | Jobs")),
            ("li hiring", .linkedin, li("We interviewed 40 patients about health apps","Home | My Network | Post | Notifications | Jobs")),
            ("rd plain+bar", .reddit, rd("My cat judges me","Home | Communities | Create | Chat | Inbox")),
            ("rd games", .reddit, rd("Which level 5 boss is hardest","Home | Answers | Create | Chat | Inbox")),
            ("tt plain+bar", .tiktok, tt("5 minute pasta #fyp","Home | Shop | Inbox | Profile")),
            ("tt recipe", .tiktok, tt("Total cost $4, no delivery needed","Home | Friends | Inbox | Profile")),
            ("x flight", .x, x("Paid $300 for a flight and they lost my bag. The tracking says it is in heaven")),
            ("x doctor", .x, x("Doctor: any pain? Me: the insurance form")),
            ("x two-line", .x, ["Post","Sample Person","@sampleperson","Mom: the settings on this phone are possessed","Me: that is your calendar"]+xf),
            ("x web signed out", .x, ["X | Log in | Sign up","Sample Person","@sampleperson","Never read your old messages"]+xf),
            ("ig caption", .instagram, ig("Our delivery driver delivered this and left","Home | Search | Reels | Shop | Profile")),
            ("ig music", .instagram, ig("My podcast playlist has seen things")),
            ("fb recipe", .facebook, fb("Grandma's receipt drawer had this recipe","Home | Friends | Notifications | Menu")),
            ("li offer", .linkedin, li("I left banking to bake. Here is what mail carriers taught me","Home | My Network | Post | Notifications 3 | Jobs")),
            ("rd money", .reddit, rd("My bank balance is a game I lose","Home | Communities | Create | Chat | Inbox")),
            ("tt travel", .tiktok, tt("Hidden walking route in Lisbon #fyp","Home | Shop | Inbox | Profile")),
            ("tt no shop", .tiktok, tt("Doctor reacts to health trends","Home | Friends | Inbox 2 | Profile")),
            ("threads", .threads, ["Threads","sampleuser","My calendar is lying to me","48 replies | 1.2K likes","Reply to sampleuser..."]),
            ("bsky", .bluesky, ["Post","Sample","@sample.bsky.social","I have opened 40 tabs about sleep","12 reposts | 88 likes","Write your reply"]),
            ("yt short", .youtube, ["Shorts","@samplechannel | Subscribe","I ranked every airport breakfast","1.2K likes","Home | Shorts | Subscriptions | You"]),
            ("x in the feed", .x, ["For you | Following", "Sample Person @sampleperson · 5h",
                "My bank called to check on me", "48 | 1.2K | 18.4K | 1.2M", "Home | Search | Notifications | Messages"]),
            ("a post from X shared on Instagram", .instagram, ["Instagram", "sample.memes | Follow",
                "@sampleperson · 5h", "7:42 PM · Dec 3, 2026 · 1.2M Views", "Liked by robin and 2,431 others",
                "View all 48 comments"]),
            ("tiktok without a handle", .tiktok, ["LIVE | Following | Shop | For You", "18.4K", "310", "1,204", "88",
                "samplecook", "Home | Shop | Inbox | Profile"]),
        ]
        for (name, platform, rows) in posts {
            XCTAssertEqual(PhotoAnalyzer.social(in: screen(rows)), .post(platform), name)
        }
    }

    func testPrivateScreensStayOutWhateverTheyCarry() {
        let screens: [(String, [String])] = [
            ("Messages with tweet link", ["Taylor","iMessage","Today 7:42 PM","Sample Person @sampleperson","1,204 Reposts 18.4K Likes 1.2M Views","x.com","lol","Delivered","iMessage"]),
            ("messages, shared tweet image, no keyword", ["Taylor","Today 9:12 AM","Sample Person","@sampleperson","My dog opened the fridge","7:42 PM · Dec 3, 2026 · 1.2M Views","1,204 Reposts 310 Quotes 18.4K Likes","haha this is you","Read 9:14 AM","Text Message"]),
            ("IG DM shared post", ["sampleuser","Active 5m ago","sample.kitchen","Liked by robin and 2,431 others","View all 48 comments","this is so us","Message..."]),
            ("bank", ["Sample Bank","Checking ...1234","Available balance","$1,204.55","Recent transactions","Transfer | Deposit | Pay"]),
            ("code", ["Your Instagram code is 123456","Don't share it"]),
            ("LinkedIn email", ["Inbox","LinkedIn","You appeared in 12 searches","Alex Sample · 2nd","Like | Comment | Repost | Send","Unsubscribe"]),
            ("news article", ["Sample Times","City council votes on park","By A. Reporter · 5 min read","Share on Facebook | Share on X","38 comments"]),
            ("App store IG", ["Instagram","Instagram, Inc.","Get","4.7 | 26M Ratings","What's New","Version History"]),
            ("lock screen", ["7:42","Tuesday, December 3","Instagram","robin and 12 others liked your post","now"]),
            ("group text", ["Family Group","5 People","Mom","Liked an image","Did you see the 48 comments?","Text Message"]),
            ("medical", ["MyChart","Test Results","Patient: Sample","View all 12 results"]),
            ("receipt", ["Order #1204","Subtotal $18.40","Total $20.10","Track package"]),
            ("Snapchat chat", ["Robin","Robin saved a snap","1,204 views","Send a chat"]),
            ("IG login", ["Instagram","Username","Password","Log in","Forgot password?"]),
            ("WhatsApp w/ X shot", ["Robin","last seen today at 9:12 AM","Sample Person","@sampleperson","7:42 PM · Dec 3, 2026 · 1.2M Views","1,204 Reposts 310 Quotes 18.4K Likes","Post your reply","hahaha 9:13 AM","Type a message"]),
            ("X DM", ["Sample Person","@sampleperson","Shared a post","My dog opened the fridge","1,204 Reposts 310 Quotes 18.4K Likes","that is my dog","Start a message"]),
            ("Messenger share", ["Jamie","Active now","Sample Group","Like | Comment | Share","38 comments","omg","Aa"]),
            ("LinkedIn DM", ["Alex Sample","Mobile · 2h ago","Hi, are you open to a role?","1,204 reactions","Like | Comment | Repost | Send","Write a message..."]),
            ("X notifications", ["Notifications","All | Verified | Mentions","robin liked your post","Alex reposted your post","1,204 Reposts 18.4K Likes","Home | Search | Notifications | Messages"]),
            ("IG activity", ["Notifications","Today","robin and 48 others liked your reel","sampleuser started following you | Follow"]),
            ("Reddit email", ["From: Reddit","Subject: Top posts in r/funny","r/funny","1.1K comments","Join the conversation","Unsubscribe"]),
            ("bank 2", ["Good morning, Sam","Everyday Checking","$1,204.55","Available balance","Pay bills | Transfer | Deposit"]),
            ("2FA", ["X","Enter your verification code","We sent it to s***@sample.com","Next"]),
            ("maps", ["Sample Cafe","12 min · 3.4 miles","4.7 (1,204 reviews)","Directions | Call | Website"]),
            ("FB login", ["facebook","Mobile number or email","Password","Log in","Create new account"]),
            ("App store TikTok", ["TikTok - Videos, Shop & LIVE","Open","4.8 | 17M Ratings","Preview","For You | Following"]),
            ("pharmacy", ["Sample Pharmacy","Prescription ready","Refills left: 2","Pay now"]),
            ("Photos app", ["Library","Screenshots","1,204 Photos, 48 Videos","Library | Collections | Search"]),
            ("Slack", ["# general","Alex Sample 9:12 AM","Lol @here","3 replies","Message #general"]),
            ("Snap chat", ["Robin","TODAY","Robin","look at this 1.2M views","Delivered","Send a chat"]),
        ]
        for (name, rows) in screens {
            let result = PhotoAnalyzer.social(in: screen(rows))
            if case .post = result { XCTFail("\(name): \(result)") }
        }
    }

    private func screenshot(_ rows: [String], dark: Bool) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 300, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(gray: dark ? 0 : 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 512))
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 17, nil),
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: dark ? 1 : 0, alpha: 1),
        ]
        for (index, text) in rows.enumerated() {
            context.textPosition = CGPoint(x: 14, y: 460 - index * 105)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), context)
        }
        let data = NSMutableData()
        let output = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return data as Data
    }

    private func checkThumbnail(_ rows: [String], dark: Bool, expected: Result) async throws {
        let data = try screenshot(rows, dark: dark)
        let result: Result
        do {
            result = try await PhotoAnalyzer().readSocial(imageData: data)
        } catch {
            throw XCTSkip("Vision text recognition is unavailable on this machine.")
        }
        XCTAssertEqual(result, expected)
    }

    func testLightThumbnail() async throws {
        try await checkThumbnail(
            ["A quiet afternoon", "42 comments", "Like Comment Share"], dark: false, expected: .post(.facebook)
        )
    }

    func testDarkThumbnail() async throws {
        try await checkThumbnail(["Reels", "Mintpond", "Original audio"], dark: true, expected: .post(.instagram))
    }

    func testConversationThumbnail() async throws {
        try await checkThumbnail(["Messages", "42 comments", "Like Comment Share"], dark: false, expected: .notSocial)
    }
}
