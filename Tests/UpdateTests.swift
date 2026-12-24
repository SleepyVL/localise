import Foundation

func runUpdateTests() async
{
    let link = "https://github.com/SleepyVL/localise/releases/"

    func version(_ text: String) -> AppVersion { AppVersion(text)! }

    test("Updates: versions are compared by number, and anything odd is not a version")
    {
        expect(version("0.10") > version("0.9.9") && version("v0.3.1") > version("0.3") && version("1.0") == version("1"))
        for odd in ["", "v", "1.0-beta", "1..2", "1.2.3.4.5", "latest", "1.-2", "99999999999"] { expect(AppVersion(odd) == nil, odd) }
        expect(AppVersion(AppInfo.version) != nil)
    }

    test("Updates: only pages and files of ours are ever opened")
    {
        for fine in ["tag/v0.4", "download/v0.4/Localise-0.4.dmg"] { expect(ReleaseFeed.ourLink(link + fine) != nil, fine) }
        for bad in ["http://github.com/SleepyVL/localise/releases/tag/v1", "https://github.com.evil.com/SleepyVL/localise/releases/x", "https://evil.com/SleepyVL/localise/releases/x",
                    "https://github.com/other/localise/releases/x", link + "../../other", link + "%2e%2e/x", "https://a:b@github.com/SleepyVL/localise/releases/x",
                    "https://github.com:444/SleepyVL/localise/releases/x", "file:///Applications", ""] { expect(ReleaseFeed.ourLink(bad) == nil, bad) }
    }

    test("Updates: answers that make no sense are left out")
    {
        func read(_ json: String) -> [AppRelease]? { ReleaseFeed.read(Data(json.utf8)) }
        expect(read("not json") == nil && read("{\"message\":\"limit\"}") == nil)
        expectEqual(read("[]")?.count, 0)
        expectEqual(read("[1,{},{\"tag_name\":\"v9\"},{\"tag_name\":\"v9\",\"html_url\":\"https://evil.com/x\"}]")?.count, 0)
        let plain = read("[{\"tag_name\":\"v9\",\"html_url\":\"\(link)tag/v9\",\"assets\":[{\"browser_download_url\":\"https://evil.com/a.dmg\"}]}]")
        expectEqual(plain?.first?.download.absoluteString, link + "tag/v9", "without a file of ours, the page")
        func file(_ more: String) -> ReleaseFile? { read("[{\"tag_name\":\"v9\",\"html_url\":\"\(link)tag/v9\",\"assets\":[{\"browser_download_url\":\"\(link)download/v9/a.dmg\"\(more)}]}]")?.first?.file }
        let sum = String(repeating: "aB", count: 32)
        expectEqual(file(",\"size\":7,\"digest\":\"sha256:\(sum)\"")?.sha256, sum.lowercased())
        for odd in ["", ",\"size\":7", ",\"size\":0,\"digest\":\"sha256:\(sum)\"", ",\"size\":7,\"digest\":\"md5:\(sum)\"", ",\"size\":7,\"digest\":null", ",\"size\":7,\"digest\":\"sha256:12\""]
        {
            expect(file(odd) == nil, "cannot be checked, so it is not installed: \(odd)")
        }
        expect(ReleaseFeed.read(Data(repeating: 32, count: ReleaseFeed.MOST_BYTES + 1)) == nil)
    }

    await asyncTest("Updates: the newest version is offered with everything since this one, and how to install is left out")
    {
        guard let server = StubServer(script: "stub_releases.py", arguments: []) else { return expect(false, "the pretend GitHub started") }
        defer { server.stop() }
        setenv("LOCALISE_RELEASES", "http://127.0.0.1:\(server.port)/", 1)
        defer { unsetenv("LOCALISE_RELEASES") }
        let found = await ReleaseFeed.fetch() ?? []
        expectEqual(found.map(\.version.text), ["99.0", "98.0", "0.3.0"], "newest first, without the draft")
        let news = UpdateNews.available(found, current: version("0.3.1"))
        expectEqual(news?.title, "Localise 99.0 is available")
        expectEqual(news?.parts.map(\.version.text), ["99.0", "98.0"])
        expectEqual(news?.download?.lastPathComponent, "Localise-99.0.dmg")
        expect(news?.file?.url == news?.download && news?.file?.bytes == 960_000 && news?.file?.sha256.count == 64)
        expectEqual(news?.lines, ["Reads long messages twice as fast.", "Talks to more kinds of model.", "Smaller download."])
        expect(news?.hasMore == true && news?.parts.contains { $0.notes.contains("Intel") || $0.notes.contains("Open the file") } == false)
        expect(UpdateNews.available(found, current: version("99.0")) == nil)
    }

    await asyncTest("Updates: no answer is not taken for being up to date")
    {
        guard let server = StubServer(script: "stub_releases.py", arguments: ["403"]) else { return expect(false, "the pretend GitHub started") }
        setenv("LOCALISE_RELEASES", "http://127.0.0.1:\(server.port)/", 1)
        defer { unsetenv("LOCALISE_RELEASES") }
        let refused = await ReleaseFeed.fetch()
        expect(refused == nil)
        server.stop()
        let gone = await ReleaseFeed.fetch()
        expect(gone == nil)
    }

    test("Updates: a small update fits in the box, a big one has more to see")
    {
        let small = ReleaseNotes.short("- **Fixes a crash.**\n- Starts [faster](https://x.y)")
        expectEqual(small.lines, ["Fixes a crash.", "Starts faster"])
        expect(!small.more)
        expect(ReleaseNotes.short("- One\n- Two\n- Three\n- Four").more)
        let long = ReleaseNotes.short("It now " + String(repeating: "really ", count: 40) + "works.")
        expect(long.more && long.lines.count == 1 && long.lines[0].count <= ReleaseNotes.LONGEST_LINE + 1 && long.lines[0].hasSuffix("really…"), "\(long)")
        expect(!ReleaseNotes.short("").more && ReleaseNotes.short("").lines.isEmpty)
    }

    test("Updates: after an update, the changes since the last version used are shown")
    {
        let file = "# Changes\n\nWords.\n\n## 0.4\n\n- Four\n\n## 0.3.1\n- Three\n## 0.2\n- Two\n"
        func here(_ now: String, _ before: String?) -> [String]? { UpdateNews.here(file, current: version(now), before: before.flatMap(AppVersion.init))?.parts.map(\.notes) }
        expectEqual(here("0.4", "0.3.1"), ["- Four"])
        expectEqual(here("0.4", "0.2"), ["- Four", "- Three"])
        expectEqual(here("0.4", nil), ["- Four"], "from a version that kept no note of itself")
        expectEqual(here("0.3.1", "0.2"), ["- Three"], "nothing from later on")
        expect(here("0.5", "0.4") == nil, "nothing was written about it")
    }

    test("Updates: this version is in CHANGES.md, and older settings are taken for an update but new ones are not")
    {
        let url = URL(fileURLWithPath: TestRun.testsFolder).deletingLastPathComponent().appendingPathComponent("CHANGES.md")
        let news = UpdateNews.here(try String(contentsOf: url, encoding: .utf8), current: version(AppInfo.version), before: nil)
        expectEqual(news?.title, "Updated to Localise \(AppInfo.version)")
        expect(news?.lines.isEmpty == false)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data("{\"forceDark\":true}".utf8))
        expect(old.lastVersion.isEmpty && old.checksForUpdates && old.skippedVersion.isEmpty)
        expectEqual(AppSettings().lastVersion, AppInfo.version)
        var kept = AppSettings()
        (kept.checksForUpdates, kept.skippedVersion, kept.lastVersion) = (false, "9.9", "0.1")
        expectEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(kept)), kept)
    }
}
