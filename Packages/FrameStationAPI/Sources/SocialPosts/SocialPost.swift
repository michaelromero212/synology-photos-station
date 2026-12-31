#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Whether a page of recognized text is a post on a social app, and whose.
///
/// One set of rules for everyone who reads a screenshot. The iPhone reads with
/// Vision (`PhotoAnalyzer.readSocial`), the NAS with its own reader
/// (NAS-ANALYSIS.md §10), and both ask here, so a screenshot lands in Social
/// Media for the same reasons whoever read it.
///
/// A module of its own, with nothing but Foundation under it: the part of the
/// app that looks at photos may not depend on anything that could send one
/// (`AnalysisBoundaryTests`), and the server builds on Linux.
public enum SocialPost {
    /// Bumped when the same lines could get a different answer. The NAS then
    /// reads its screenshots again.
    public static let rulesVersion = 1

    public enum Platform: String, CaseIterable, Sendable {
        case x, instagram, facebook, linkedin, tiktok, threads, reddit, youtube, snapchat, pinterest, bluesky
    }

    public enum Result: Equatable, Sendable {
        case post(Platform)
        case notSocial
        case unsure
    }

    /// One recognized line and where it was, as fractions of the page with
    /// the origin at the bottom left, as Vision has it. Only the rules see it.
    public struct Line: Sendable {
        public let text: String
        public let box: CGRect

        public init(text: String, box: CGRect) {
            self.text = text
            self.box = box
        }
    }

    /// Whose post a page shows, if it shows one.
    ///
    /// Goes by a page's furniture, its titles, buttons, counts and fields,
    /// and never by what a post says. A joke about a bank app isn't a bank,
    /// and most posts worth saving mention money, food, work or a message.
    public static func find(in lines: [Line]) -> Result {
        let page = Page(lines)
        guard !page.rows.isEmpty, !page.isPrivate else { return .notSocial }
        return page.platform
    }

    /// One pattern, compiled once: tens of thousands of pages go through.
    private struct Pattern: @unchecked Sendable {
        private let expression: NSRegularExpression

        init(_ pattern: String) {
            // Every pattern is written out below, and the tests reach them all.
            expression = try! NSRegularExpression(pattern: pattern, options: .anchorsMatchLines)
        }

        func matches(_ text: String) -> Bool { count(text) > 0 }

        func count(_ text: String) -> Int {
            expression.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
        }
    }

    /// Recognized lines as rows from top to bottom, without the app's own
    /// tab bar.
    private struct Page {
        struct Row {
            let boxes: [String]
            let y: CGFloat
            var text: String { boxes.joined(separator: " ") }
        }

        let rows: [Row]
        let text: String
        /// Every box on its own, for a label that has to stand alone.
        let labels: [(text: String, y: CGFloat)]

        init(_ lines: [Line]) {
            // Vision often gives each button its own box. Join only neighbors
            // on the same baseline, so a list of menu commands can't make a row.
            var grouped: [[Line]] = []
            for line in lines.sorted(by: { $0.box.midY > $1.box.midY }) {
                if let first = grouped.last?.first,
                   first.box.midY - line.box.midY < max(0.008, min(first.box.height, line.box.height) * 0.55) {
                    grouped[grouped.count - 1].append(line)
                } else {
                    grouped.append([line])
                }
            }
            rows = grouped.map { group in
                Row(boxes: group.sorted { $0.box.minX < $1.box.minX }.map { Self.tidy($0.text) }, y: group[0].box.midY)
            }.filter { !($0.y < 0.15 && Self.isTabBar($0.text)) }
            text = rows.map(\.text).joined(separator: "\n")
            labels = rows.flatMap { row in row.boxes.map { ($0, row.y) } }
        }

        private static func tidy(_ text: String) -> String {
            text.lowercased()
                .replacingOccurrences(of: "•", with: "·")
                .replacingOccurrences(of: "’", with: "'")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        /// A row at the foot made of tab names. "Notifications" there is a
        /// place to go, not the page. Told by its makeup, since a badge, a
        /// missed label or an app update changes the exact words.
        private static func isTabBar(_ row: String) -> Bool {
            var words = row.split(whereSeparator: { !$0.isLetter }).map(String.init)
            let all = words.count
            var tabs = 0
            for name in ["my network", "for you"] where row.contains(name) {
                tabs += 1
                words.removeAll { name.split(separator: " ").contains(Substring($0)) }
            }
            let known = words.filter(tabNames.contains)
            tabs += known.count
            return tabs >= 3 && (words.count - known.count) * 3 <= all
        }

        private static let tabNames: Set<String> = [
            "home", "search", "explore", "reels", "shorts", "video", "watch", "friends", "marketplace",
            "groups", "network", "post", "notifications", "jobs", "communities", "answers", "create",
            "chat", "inbox", "shop", "discover", "subscriptions", "library", "you", "profile", "menu",
            "messages", "activity", "feeds", "saved", "stories", "spotlight", "map", "camera",
        ]

        // MARK: - Private screens

        /// A conversation, or a screen no one would call a post. It wins over
        /// a whole quoted post: that one was sent to somebody.
        var isPrivate: Bool {
            if labels.contains(where: { Self.receipt.matches($0.text) }) { return true }
            // What waits to be typed in, just above the keyboard or the edge.
            if labels.contains(where: { $0.y < 0.5 && Self.compose.matches($0.text) }) { return true }
            // Times standing alone after what was said, once per message. The
            // clock in the status bar is at the very top.
            if labels.filter({ $0.y < 0.93 && Self.messageTime.matches($0.text) }).count >= 2 { return true }
            if labels.contains(where: { Self.label.matches($0.text) }) { return true }
            if Self.header.count(text) >= 2 || rows.prefix(3).contains(where: { Self.emailTop.matches($0.text) }) {
                return true
            }
            // Somebody's name and "liked your post", over and over.
            if Self.aboutYou.count(text) >= 2 { return true }
            // A screen says what it is at the top, in a word or two. A
            // sentence up there is what someone wrote.
            return rows.prefix(3).filter { $0.y > 0.4 }.flatMap(\.boxes).contains { box in
                box.split(separator: " ").filter { $0.contains(where: \.isLetter) }.count <= 4 && !box.hasPrefix("@") && Self.title.matches(box)
            }
        }

        private static let receipt = Pattern(
            #"^(delivered|sent|opened|typing(\.\.\.|…)?|active now|active \d+ ?[a-z]+ ago|last seen .+"#
                + #"|(read|seen|today|yesterday|(mon|tues|wednes|thurs|fri|satur|sun)day)( at)? \d{1,2}[:.]\d{2}( ?[ap]m)?"#
                + #"|\d+ people|(your )?messages (and calls )?are .*encrypted.*)$"#
        )
        private static let compose = Pattern(
            #"^(\+ ?)?(imessage|text message( · (sms|rcs))?|(rcs|sms) message|aa"#
                + #"|(send|type|write|start|new) (a |an )?(message|chat|reply|snap)|type here|message( #?[\w.-]+)?)( ?(\.\.\.|…))?$"#
        )
        private static let messageTime = Pattern(#"(^|[^·|\d] ?)\b\d{1,2}[:.]\d{2}( ?[ap]m)?( ?(✓+|/+|w+))?$"#)
        private static let header = Pattern(#"^(from|to|subject|cc|bcc|reply-to) ?: ?\S"#)
        private static let aboutYou = Pattern(
            #"\b(liked|loved|reposted|commented on|replied to|mentioned|tagged|shared) (you\b|your\b)|\b(started following|sent) you\b"#
        )
        private static let emailTop = Pattern(#"^(from|subject) ?: ?\S"#)
        /// Buttons and labels that belong to one kind of screen, and stand
        /// alone there.
        private static let label = Pattern(
            #"^((available|current|account) balance|recent transactions|pay (bills|now)|deposit|transfer"#
                + #"|subtotal\b.*|(order )?total:? ?[$£€]?[\d.,]+|order ?#.*|track (package|order)|add to (cart|bag)|check ?out"#
                + #"|test results|patient ?:.*|refills?( left)?\b.*|prescription ready"#
                + #"|directions|(forgot |enter |your )*password\??|username|user ?name or email|create new account"#
                + #"|(enter )?(your )?(verification|security|one.time) code.*|version history|what's new|in.app purchases?"#
                + #"|[\d.]+ ?· ?[\d.,]+[km]? ratings|unsubscribe|share on (facebook|x|twitter)( / x)?"#
                + #"|<?[\w.+-]+@[\w-]+(\.\w+)+>?)$"#
        )
        private static let title = Pattern(
            #"\b(i?messages?|whatsapp|messenger|telegram|chats?|inbox|mailboxes|mail|active now|send a chat|write a message|notifications?|notification center"#
                + #"|swipe up to|home screen|app library|widgets|wallet|bank|banking|checking|savings|balance|payments?|transfer"#
                + #"|medical|mychart|test results|receipt|invoice|orders?|cart|maps|directions|calendar|all.day|reminders"#
                + #"|photos|albums|files|icloud|screenshots|recents|sign in|log in to|password|verification|security code"#
                + #"|settings|accounts center|app store|in.app purchases|ratings|related articles"#
                + #"|now playing|podcasts?|playlist|game over|level \d+|high score|unsubscribe)\b"#
        )

        // MARK: - Posts

        /// The platform whose own furniture is here twice over. A post shared
        /// on another platform carries both, and belongs where it was seen:
        /// X is last, since its posts are the ones shared everywhere.
        var platform: Result {
            let top = rows.filter { $0.y > 0.65 }.map(\.text).joined(separator: "\n")
            let bottom = rows.filter { $0.y < 0.35 }.map(\.text).joined(separator: "\n")
            func has(_ pattern: Pattern) -> Bool { pattern.matches(text) }
            func titled(_ pattern: Pattern) -> Bool { pattern.matches(top) }

            // Counts beside icons, which Vision can't name: "48  1.2K  18K".
            let countRow = rows.map { row in
                row.text.split(separator: " ").filter { P.bareCount.matches(String($0)) }.count
            }.max() ?? 0
            let countColumn = rows.filter { $0.boxes.last.map(P.bareCount.matches) == true }.count
            let comments = has(P.comments), likes = has(P.likes), shares = has(P.shares)
            let views = has(P.views), reposts = has(P.reposts), replies = has(P.replies)
            let follow = has(P.follow), handle = has(P.handle), add = P.addComment.matches(bottom)
            let linkedInButtons = has(P.linkedInButtons), facebookButtons = has(P.facebookButtons)
            let community = has(P.community), sound = has(P.sound), feed = titled(P.tiktokFeed)
            let liked = has(P.likedBy), allComments = has(P.allComments)
            let reply = has(P.postYourReply), stamp = has(P.stamp), byline = has(P.byline)
            let sky = has(P.sky), degree = has(P.degree), reactions = has(P.reactions)
            let thread = titled(P.threads), subscribe = has(P.subscribe)
            let story = titled(P.storyTop) && P.storyBottom.matches(bottom)

            let found: Platform? =
                if feed && (sound || handle || has(P.tiktokComment) || countColumn >= 3)
                    || sound && (has(P.tiktokComment) || has(P.fyp) || titled(P.tiktok)) {
                    .tiktok
                } else if linkedInButtons && (degree || reactions || comments || reposts || follow)
                    || degree && reactions && (comments || reposts) {
                    .linkedin
                } else if facebookButtons && (comments || shares || has(P.facebookComments))
                    || has(P.mostRelevant) && has(P.writeComment) {
                    .facebook
                } else if story || liked && (allComments || add || follow || countRow >= 2)
                    || allComments && (add || likes || follow)
                    || titled(P.instagram) && (liked || allComments || add || has(P.originalAudio)) {
                    .instagram
                } else if community && (comments || has(P.votes) || countRow >= 2) {
                    .reddit
                } else if thread && (has(P.threadReply) || replies && likes)
                    || has(P.replyToThread) && (likes || reposts) {
                    .threads
                } else if has(P.subscribers) && subscribe && (views || comments)
                    || subscribe && views && comments
                    || titled(P.shorts) && subscribe && (handle || likes || has(P.remix)) {
                    .youtube
                } else if titled(P.snapTop) && (has(P.snapMore) || titled(P.snapchat) && views) {
                    .snapchat
                } else if has(P.pins) && has(P.saveOrVisit)
                    || has(P.moreLikeThis) && has(P.visitSite) && has(P.save) {
                    .pinterest
                } else if sky && (reposts || likes || replies || has(P.writeYourReply) || countRow >= 3) {
                    .bluesky
                } else if !sky && (reply && (handle || views || reposts || stamp || likes)
                    || stamp && (views || reposts || has(P.bookmarks))
                    || reposts && (has(P.bookmarks) || has(P.quotes)) && (likes || views)
                    || byline && countRow >= 3) {
                    .x
                } else {
                    nil
                }
            if let found { return .post(found) }
            // A preview costs the NAS a new file. Reserve it for a recognizable
            // piece of post UI whose supporting detail may be too small to read.
            let partial = linkedInButtons || facebookButtons || feed || liked || allComments || reply
                || sky || sound || stamp || byline || community && handle
            return partial ? .unsure : .notSocial
        }

        private enum P {
            private static let n = #"\b[0-9]+(?:[.,][0-9]+)*[kmb]? "#
            static let bareCount = Pattern(#"^[0-9]+(?:[.,][0-9]+)*[kmb]?$"#)
            static let comments = Pattern(n + #"comments?\b"#)
            static let likes = Pattern(n + #"likes?\b"#)
            static let shares = Pattern(n + #"shares?\b"#)
            static let views = Pattern(n + #"views?\b"#)
            static let reposts = Pattern(n + #"(reposts?|retweets?)\b"#)
            static let replies = Pattern(n + #"replies\b"#)
            static let quotes = Pattern(n + #"quotes?( tweets)?\b"#)
            static let bookmarks = Pattern(n + #"bookmarks?\b"#)
            static let reactions = Pattern(n + #"reactions?\b"#)
            static let votes = Pattern(#"\b(upvotes?|downvotes?|votes?|join the conversation)\b"#)
            static let follow = Pattern(#"\bfollow\b"#)
            static let handle = Pattern(#"(^|\s)@[a-z0-9_]+"#)
            static let addComment = Pattern(#"\badd a comment\b"#)
            static let tiktokComment = Pattern(#"\badd comment\b"#)
            static let writeComment = Pattern(#"\bwrite a comment\b"#)
            static let writeYourReply = Pattern(#"\bwrite your reply\b"#)
            static let postYourReply = Pattern(#"\bpost your reply\b"#)
            static let mostRelevant = Pattern(#"\bmost relevant\b"#)
            static let facebookComments = Pattern(#"\b(most relevant|write a comment)\b"#)
            static let linkedInButtons = Pattern(#"\blike[^\w\n]+comment[^\w\n]+repost[^\w\n]+send\b"#)
            static let facebookButtons = Pattern(#"\blike[^\w\n]+comment[^\w\n]+share\b"#)
            static let community = Pattern(#"\br/[a-z0-9_]+\b"#)
            static let sound = Pattern(#"\boriginal sound\b"#)
            static let originalAudio = Pattern(#"\boriginal audio\b"#)
            static let fyp = Pattern(#"#fyp\b"#)
            static let tiktok = Pattern(#"\btiktok\b"#)
            /// X has the same two the other way around.
            static let tiktokFeed = Pattern(#"\bfollowing\b.*\bfor you\b"#)
            static let likedBy = Pattern(#"\bliked by .+ and (?:[0-9,.km]+ )?others\b"#)
            static let allComments = Pattern(#"\bview all [0-9,.km]+ comments\b"#)
            static let instagram = Pattern(#"^(instagram|reels)\b"#)
            static let storyTop = Pattern(#"\b(your story|close friends)\b"#)
            static let storyBottom = Pattern(#"\b(activity|highlights?)\b"#)
            /// "7:42 PM · Dec 3, 2026", and "19:42 · 3 Dec 26" abroad.
            static let stamp = Pattern(
                #"\d{1,2}[:.]\d{2}( ?[ap]m)? ?· ?([a-z]{3,9}\.? \d{1,2},? (20)?\d\d|\d{1,2} [a-z]{3,9}\.? (20)?\d\d)\b"#
            )
            /// A name, "@handle · 5h", as X heads a post in the feed. In a
            /// thumbnail the dot is a pixel or two, and reads as any mark or none.
            static let byline = Pattern(
                #"@[a-z0-9_]+(\.\.\.|…)? ?[·.,*\-–] ?(\d{1,2} ?[smhd]|[a-z]{3} \d{1,2})\b|@[a-z0-9_]+(\.\.\.|…)? \d{1,2}[smhd]\b"#
            )
            static let sky = Pattern(#"@[\w-]+\.bsky\.social\b"#)
            static let threads = Pattern(#"^(threads|thread|threads\.(net|com))$"#)
            static let threadReply = Pattern(#"\b(reply to|add to thread|view activity)\b"#)
            static let replyToThread = Pattern(#"\breply to thread\b"#)
            static let degree = Pattern(#"· ?(1st|2nd|3rd)\b"#)
            static let subscribe = Pattern(#"\bsubscribe\b"#)
            static let subscribers = Pattern(#"\bsubscribers?\b"#)
            static let shorts = Pattern(#"\bshorts\b"#)
            static let remix = Pattern(#"\bremix\b"#)
            static let snapTop = Pattern(#"\b(spotlight|snap story|public story)\b"#)
            static let snapMore = Pattern(#"\b(view snap|more snaps|remix snap)\b"#)
            static let snapchat = Pattern(#"\bsnapchat\b"#)
            static let pins = Pattern(#"\b(related pins|see more pins)\b"#)
            static let saveOrVisit = Pattern(#"\b(save|visit site)\b"#)
            static let moreLikeThis = Pattern(#"\bmore like this\b"#)
            static let visitSite = Pattern(#"\bvisit site\b"#)
            static let save = Pattern(#"\bsave\b"#)
        }
    }
}
