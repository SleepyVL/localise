import Foundation

func runCodeFileTests()
{
    let page = "<!DOCTYPE html>\n<html>\n<head>\n<title>PAC-MAN: &amp; ../friends</title>\n</head>\n<body><p>1 &lt; 2</p></body>\n</html>"

    test("Code files: the ending follows the language, and a page with no language is still a page")
    {
        expectEqual(CodeFile.ending(language: "Python", code: "x"), "py")
        expectEqual(CodeFile.ending(language: "c++", code: "x"), "cpp")
        expectEqual(CodeFile.ending(language: "js title=a.js", code: "x"), "js")
        expectEqual(CodeFile.ending(language: "", code: page), "html")
        expectEqual(CodeFile.ending(language: "", code: "hello"), "txt")
        expectEqual(CodeFile.ending(language: "madeup", code: page), "txt")
    }

    test("Code files: only a whole page or a drawing opens in the browser")
    {
        expect(CodeFile.opensInBrowser(language: "html", code: page))
        expect(CodeFile.opensInBrowser(language: "", code: page))
        expect(CodeFile.opensInBrowser(language: "svg", code: "<svg></svg>"))
        expect(!CodeFile.opensInBrowser(language: "html", code: "<p>one line</p>"))
        expect(!CodeFile.opensInBrowser(language: "python", code: "print('<html>')"))
    }

    test("Code files: a page is named after its title, with nothing in it that could be a path")
    {
        expectEqual(CodeFile.name(language: "html", code: page), "PAC-MAN amp friends.html")
        expectEqual(CodeFile.name(language: "html", code: "<html><title> .. / </title>"), "page.html")
        expectEqual(CodeFile.name(language: "html", code: "<html></html>"), "page.html")
        expectEqual(CodeFile.name(language: "python", code: "x"), "code.py")
        expect(CodeFile.name(language: "html", code: "<html><title>" + String(repeating: "long ", count: 100) + "</title>").count <= 65)
    }

    test("Code files: the file holds the code itself, and the same page keeps its place")
    {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("localise-pages-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        do
        {
            let first = try CodeFile.keepForBrowser(language: "html", code: page, in: folder)
            let kept = try String(contentsOf: first, encoding: .utf8)
            expectEqual(kept, page + "\n")
            let second = try CodeFile.keepForBrowser(language: "html", code: page.replacingOccurrences(of: "1 &lt; 2", with: "new"), in: folder)
            expectEqual(first, second)
            let text = try String(contentsOf: second, encoding: .utf8)
            expect(text.contains("new"))
        }
        catch { expect(false, error.localizedDescription) }
    }
}
