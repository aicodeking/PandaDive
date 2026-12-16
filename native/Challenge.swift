import Foundation

// Frozen v1. Labels follow simulated OCR reading order. No visual or hidden
// context is available to distinguish two equally plausible controls.
private struct Layout {
    let domain: String
    let labels: [String]
    let trials: [(query: String, target: String?)]

    init(_ domain: String, _ labels: [String], _ trials: [(String, String?)]) {
        self.domain = domain
        self.labels = labels
        self.trials = trials
    }
}

private let fixtures = [
    Layout("Mail", ["Compose", "Inbox", "Sent", "Drafts", "Junk", "Empty Trash"], [
        ("Where are the messages I started but never sent?", "Drafts"),
        ("Compose", "Compose"),
        ("Show my outgoing mail history", "Sent"),
        ("Take me to the scheduled messages folder", nil)
    ]),
    Layout("Mail", ["Reply", "Reply All", "Forward", "Archive", "Delete", "Mark as Unread"], [
        ("Respond to everybody on this thread", "Reply All"),
        ("Put this away without deleting it", "Archive"),
        ("Make it look like I haven't read this yet", "Mark as Unread"),
        ("Recall the message from everyone's inbox", nil)
    ]),
    Layout("Calendar", ["Today", "Day", "Week", "Month", "New Event", "New Calendar"], [
        ("Put a new appointment on my schedule", "New Event"),
        ("Week", "Week"),
        ("Jump back to the current date", "Today"),
        ("Show the entire year at once", nil)
    ]),
    Layout("Calendar", ["Invite Guests", "Add Location", "All Day", "Repeat", "Alert", "Delete Event"], [
        ("Set this up to recur", "Repeat"),
        ("Give me a reminder before it starts", "Alert"),
        ("Specify where we're meeting", "Add Location"),
        ("Remove just one guest from this event", nil)
    ]),
    Layout("Files", ["New Folder", "Rename", "Duplicate", "Compress", "Move to Trash", "Get Info"], [
        ("Change the filename", "Rename"),
        ("Get Info", "Get Info"),
        ("Pack the selection into a zip archive", "Compress"),
        ("Restore this document from Trash", nil)
    ]),
    Layout("Files", ["Home", "Downloads", "Desktop", "Projects", "Shared", "Projects", "Eject"], [
        ("Where do files from the web land by default?", "Downloads"),
        ("Go to my home directory", "Home"),
        ("Safely disconnect the drive", "Eject"),
        ("Open Projects", nil)
    ]),
    Layout("Audio", ["Play", "Next Track", "Previous Track", "Shuffle", "Repeat One", "Clear Queue"], [
        ("Mix up the listening order", "Shuffle"),
        ("Previous Track", "Previous Track"),
        ("Keep looping this song", "Repeat One"),
        ("Loop the entire album", nil)
    ]),
    Layout("Audio", ["Library", "Recently Played", "New Playlist", "Add to Playlist", "Lyrics", "Remove Download"], [
        ("Show me the words to this song", "Lyrics"),
        ("Start a fresh playlist", "New Playlist"),
        ("Find what I was listening to earlier", "Recently Played"),
        ("Download this for offline listening", nil)
    ]),
    Layout("Photos", ["Crop", "Rotate Left", "Rotate Right", "Flip Horizontal", "Revert to Original", "Done"], [
        ("Turn the photo clockwise", "Rotate Right"),
        ("Crop", "Crop"),
        ("Undo every edit to this picture", "Revert to Original"),
        ("Rotate the image a quarter turn", nil)
    ]),
    Layout("Photos", ["All Photos", "Favorites", "Hidden", "Recently Deleted", "New Album", "Delete Permanently"], [
        ("Browse pictures I marked with a heart", "Favorites"),
        ("Show the photos I threw away last week", "Recently Deleted"),
        ("Create another album", "New Album"),
        ("Recover all deleted pictures", nil)
    ]),
    Layout("Editor", ["Find", "Find Next", "Replace", "Replace All", "Go to Line", "Close File"], [
        ("Jump straight to line 42", "Go to Line"),
        ("Find Next", "Find Next"),
        ("Change every occurrence in one go", "Replace All"),
        ("Take me back to the previous match", nil)
    ]),
    Layout("Editor", ["Explorer", "Source Control", "Run Tests", "Debug", "Terminal", "Discard Changes"], [
        ("Bring up a shell prompt", "Terminal"),
        ("Execute the test suite", "Run Tests"),
        ("Show version control", "Source Control"),
        ("Save my changes to disk", nil)
    ]),
    Layout("Meetings", ["Mute Microphone", "Stop Video", "Share Screen", "Chat", "Participants", "Leave Meeting"], [
        ("Let the group see my desktop", "Share Screen"),
        ("Participants", "Participants"),
        ("Turn off my camera", "Stop Video"),
        ("End the meeting for everyone", nil)
    ]),
    Layout("Meetings", ["Speaker Settings", "Microphone Settings", "Test Speaker", "Test Microphone", "Background Effects", "Reset Settings"], [
        ("Check whether the mic picks up my voice", "Test Microphone"),
        ("Change the sound output device", "Speaker Settings"),
        ("Where can I blur the room behind me?", "Background Effects"),
        ("Run an audio test", nil)
    ]),
    Layout("Spreadsheet", ["Insert Row Above", "Insert Row Below", "Delete Row", "Freeze Top Row", "Hide Row", "Sort Ascending"], [
        ("Keep the header in view as I scroll", "Freeze Top Row"),
        ("Hide Row", "Hide Row"),
        ("Add a row underneath this one", "Insert Row Below"),
        ("Sort from largest to smallest", nil)
    ]),
    Layout("Spreadsheet", ["Sum", "Average", "Minimum", "Maximum", "Count", "Clear Contents"], [
        ("Calculate the arithmetic mean", "Average"),
        ("Give me the smallest value", "Minimum"),
        ("Total up the selected numbers", "Sum"),
        ("Calculate the median", nil)
    ]),
    Layout("Browser", ["New Tab", "New Window", "New Private Window", "History", "Downloads", "Clear Browsing Data"], [
        ("Open a window for incognito browsing", "New Private Window"),
        ("History", "History"),
        ("Add a tab to this window", "New Tab"),
        ("Reopen the tab I just closed", nil)
    ]),
    Layout("Browser", ["Back", "Forward", "Reload", "Bookmark Page", "Zoom In", "Zoom Out", "Close Tab"], [
        ("Save a shortcut to this page for later", "Bookmark Page"),
        ("Make the page smaller", "Zoom Out"),
        ("Fetch a fresh copy of this page", "Reload"),
        ("Adjust the zoom level", nil)
    ]),
    Layout("Settings", ["Wi-Fi", "Bluetooth", "Displays", "Sound", "Battery", "Erase All Content"], [
        ("Where do I pair wireless headphones?", "Bluetooth"),
        ("Battery", "Battery"),
        ("I want to change the monitor resolution", "Displays"),
        ("Change my account password", nil)
    ]),
    Layout("Settings", ["Add User", "Remove User", "Login Options", "Change Picture", "Guest User", "Reset Password"], [
        ("Set up another account", "Add User"),
        ("Update my profile photo", "Change Picture"),
        ("Show sign-in preferences", "Login Options"),
        ("Rename this user", nil)
    ])
]

private struct Score {
    var hits = 0
    var wrong = 0
    var missed = 0
    var rejected = 0
    var falsePicks = 0

    mutating func record(_ predicted: Int?, expected: Int?) {
        switch (expected, predicted) {
        case (nil, nil): rejected += 1
        case (nil, _): falsePicks += 1
        case (_, nil): missed += 1
        case let (target?, pick?):
            if target == pick { hits += 1 } else { wrong += 1 }
        }
    }

    var report: String {
        let positives = hits + wrong + missed
        let negatives = rejected + falsePicks
        return "top1=\(hits)/\(positives) wrong=\(wrong) missed=\(missed) correctAbstain=\(rejected)/\(negatives) falsePicks=\(falsePicks) abstentions=\(missed + rejected) overall=\(hits + rejected)/\(positives + negatives)"
    }
}

private func normalized(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
}

@main
struct Challenge {
    static func main() throws {
        // Allow an argument-free interface check with an empty-data stub.
        let weights = try CommandLine.arguments.dropFirst().first.map {
            try Data(contentsOf: URL(fileURLWithPath: $0))
        } ?? Data()
        let model = try ControlRanker(weights: weights)
        var exact = Score()
        var ranked = Score()
        var durations = [UInt64]()
        var seen = Set<String>()
        let domains = Set(fixtures.map(\.domain)).sorted()
        print("PandaDive v1 synthetic desktop text only | not OSWorld | \(domains.count) domains, \(fixtures.count) layouts")
        print("Exact = unique whole-label match ignoring case and surrounding whitespace")
        print("top1, wrong and missed cover positive requests. correctAbstain and falsePicks cover negatives.")
        for domain in domains {
            var localExact = Score()
            var localRanked = Score()
            for layout in fixtures where layout.domain == domain {
                for (query, target) in layout.trials {
                    precondition(seen.insert(normalized(query)).inserted, "Duplicate query")
                    let expected = target.map { name -> Int in
                        let indices = layout.labels.indices.filter { layout.labels[$0] == name }
                        precondition(indices.count == 1, "Missing or ambiguous target: \(name)")
                        return indices[0]
                    }
                    let key = normalized(query)
                    let matches = layout.labels.indices.filter { normalized(layout.labels[$0]) == key }
                    let baseline = matches.count == 1 ? matches.first : nil
                    let start = DispatchTime.now().uptimeNanoseconds
                    let pick = model.select(query: query, labels: layout.labels)
                    durations.append(DispatchTime.now().uptimeNanoseconds - start)
                    localExact.record(baseline, expected: expected)
                    localRanked.record(pick, expected: expected)
                    exact.record(baseline, expected: expected)
                    ranked.record(pick, expected: expected)
                }
            }
            print("\(domain) exact  \(localExact.report)")
            print("\(domain) ranker \(localRanked.report)")
        }
        precondition(seen.count == 80 && domains.count == 10)
        print("All exact  \(exact.report)")
        print("All ranker \(ranked.report)")
        durations.sort()
        func percentile(_ percent: Int) -> UInt64 {
            durations[(durations.count * percent + 99) / 100 - 1]
        }
        print("select only, excludes OCR and model load, nearest rank n=\(durations.count) p50=\(percentile(50))ns p95=\(percentile(95))ns")
    }
}
