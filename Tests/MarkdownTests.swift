import Foundation

func runMarkdownTests()
{
    test("Markdown: paragraphs, headings, lists and rules")
    {
        let blocks = MarkdownParser.blocks("# Title\n\nSome text\nmore text\n\n- one\n- two\n  - nested\n1. first\n\n---")
        expectEqual(blocks, [
            .heading(level: 1, text: "Title"),
            .paragraph("Some text\nmore text"),
            .listItem(indent: 0, marker: "•", text: "one"),
            .listItem(indent: 0, marker: "•", text: "two"),
            .listItem(indent: 1, marker: "•", text: "nested"),
            .listItem(indent: 0, marker: "1.", text: "first"),
            .rule
        ])
    }

    test("Markdown: code blocks keep their text exactly, and an unfinished one still shows")
    {
        let blocks = MarkdownParser.blocks("Before\n```swift\nlet x = 1\n\n# not a heading\n```\nAfter\n```python\nprint(1)")
        expectEqual(blocks, [
            .paragraph("Before"),
            .code(language: "swift", text: "let x = 1\n\n# not a heading"),
            .paragraph("After"),
            .code(language: "python", text: "print(1)")
        ])
    }

    test("Markdown: a longer fence holds a shorter one, and code inside a list loses the list's indent")
    {
        let nested = MarkdownParser.blocks("````markdown\n```swift\nlet x = 1\n```\n````\nAfter")
        expectEqual(nested, [.code(language: "markdown", text: "```swift\nlet x = 1\n```"), .paragraph("After")])
        let inList = MarkdownParser.blocks("1. Run this:\n   ```sh\n   make\n     make install\n   ```\n2. Done")
        expectEqual(inList, [
            .listItem(indent: 0, marker: "1.", text: "Run this:"),
            .code(language: "sh", text: "make\n  make install"),
            .listItem(indent: 0, marker: "2.", text: "Done")
        ])
        expectEqual(MarkdownParser.blocks("```python title=\"a.py\"\nx\n```"), [.code(language: "python", text: "x")])
        expectEqual(MarkdownParser.blocks("Use ```inline``` here"), [.paragraph("Use ```inline``` here")])
    }

    test("Markdown: tables are tables, with alignment, short rows and bars inside cells")
    {
        let blocks = MarkdownParser.blocks("| Name | Count | Note |\n|:-----|------:|:----:|\n| a | 1 | x \\| y |\n| b | 2 |\n| `c|d` | 3 | one<br>two |\n\n> quoted\n> again")
        expectEqual(blocks, [
            .table(header: ["Name", "Count", "Note"], alignments: [.leading, .trailing, .centre],
                   rows: [["a", "1", "x | y"], ["b", "2"], ["`c|d`", "3", "one\ntwo"]]),
            .quote("quoted\nagain")
        ])
        expectEqual(MarkdownParser.blocks("a | b\n--- | ---\n1 | 2"), [.table(header: ["a", "b"], alignments: [.leading, .leading], rows: [["1", "2"]])])
        //A line with a bar but no divider under it is just text
        expectEqual(MarkdownParser.blocks("| not a table\nplain"), [.paragraph("| not a table\nplain")])
        expectEqual(MarkdownParser.blocks("a || b\n\n---"), [.paragraph("a || b"), .rule])
    }

    test("Markdown: nested lists, further lines of an item, loose lists and task lists")
    {
        let text = "1. First\n   - inner a\n     - deepest\n   - inner b\n2. Second\n   carries on here\n\n   A further paragraph of the second.\n\n3. Third\n\nNot in the list\n- [ ] to do\n- [x] done"
        expectEqual(MarkdownParser.blocks(text), [
            .listItem(indent: 0, marker: "1.", text: "First"),
            .listItem(indent: 1, marker: "•", text: "inner a"),
            .listItem(indent: 2, marker: "•", text: "deepest"),
            .listItem(indent: 1, marker: "•", text: "inner b"),
            .listItem(indent: 0, marker: "2.", text: "Second\ncarries on here"),
            .listItem(indent: 0, marker: "", text: "A further paragraph of the second."),
            .listItem(indent: 0, marker: "3.", text: "Third"),
            .paragraph("Not in the list"),
            .listItem(indent: 0, marker: "☐", text: "to do"),
            .listItem(indent: 0, marker: "☑", text: "done")
        ])
        expectEqual(MarkdownParser.blocks("- a\n    - b\n        - c\n- d").map { block -> Int in
            if case .listItem(let indent, _, _) = block { return indent }
            return -1
        }, [0, 1, 2, 0])
    }

    test("Markdown: headings, rules and quotes")
    {
        expectEqual(MarkdownParser.blocks("## Title ##\n#hashtag\n####### seven\n# C#"),
                    [.heading(level: 2, text: "Title"), .paragraph("#hashtag\n####### seven"), .heading(level: 1, text: "C#")])
        expectEqual(MarkdownParser.blocks("***\n___\n- - -\n--"), [.rule, .rule, .rule, .paragraph("--")])
        expectEqual(MarkdownParser.blocks("Text\n> a quote\nmore"), [.paragraph("Text"), .quote("a quote"), .paragraph("more")])
        expectEqual(MarkdownParser.blocks("line one\r\nline two\r\n\r\nnext"), [.paragraph("line one\nline two"), .paragraph("next")])
    }

    test("Markdown: LaTeX is kept exactly as written")
    {
        let blocks = MarkdownParser.blocks("The roots are:\n\n\\[\nx = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}\n\\]\n\n$$ E = mc^2 $$\n\n$$\na_i * b_i\n$$")
        expectEqual(blocks, [
            .paragraph("The roots are:"),
            .math("x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}"),
            .math("E = mc^2"),
            .math("a_i * b_i")
        ])
        expectEqual(MarkdownInline.segments("So \\(a_i * b_i\\) and $x_1 + x_2$ are *both* fine"),
                    [.text("So "), .math("a_i * b_i"), .text(" and "), .math("x_1 + x_2"), .text(" are *both* fine")])
        expectEqual(MarkdownInline.segments("It costs $5 and then $10 more"), [.text("It costs $5 and then $10 more")], "prices are not maths")
        expectEqual(MarkdownInline.segments("Run `echo $HOME and $PATH` now"), [.text("Run `echo $HOME and $PATH` now")], "code is left alone")
        expectEqual(MarkdownInline.segments("plain text"), [.text("plain text")])
        expectEqual(MarkdownInline.segments("an open \\( with no end"), [.text("an open \\( with no end")])
    }

    test("Markdown, streaming: a fence arriving a character at a time never shows as text")
    {
        let whole = "Here:\n```swift\nlet x = 1\n```\nDone"
        var shown: [[MarkdownBlock]] = []
        for end in whole.indices
        {
            shown.append(MarkdownParser.blocks(String(whole[...end]), streaming: true))
        }
        for blocks in shown
        {
            for block in blocks
            {
                if case .paragraph(let text) = block { expect(!text.contains("`"), "a paragraph showed \"\(text)\"") }
                if case .code(_, let text) = block { expect(!text.contains("`"), "the code showed \"\(text)\"") }
            }
        }
        expectEqual(shown.last, [.paragraph("Here:"), .code(language: "swift", text: "let x = 1"), .paragraph("Done")])
    }

    test("Markdown, streaming: a table is a table from its first row and only ever grows")
    {
        let whole = "Results:\n\n| Name | Count |\n|------|------:|\n| a | 1 |\n| b | 2 |\n\nDone"
        var wasTable = false
        var lastRows = 0
        var lastColumns = 0
        var flips = 0
        for end in whole.indices
        {
            let blocks = MarkdownParser.blocks(String(whole[...end]), streaming: true)
            let table = blocks.first { if case .table = $0 { return true } else { return false } }
            if case .table(let header, _, let rows)? = table
            {
                expect(rows.count >= lastRows, "the table lost a row")
                expect(header.count >= lastColumns, "the table lost a column")
                for row in rows { expect(!row.contains { $0.contains("---") }, "the divider showed as a row") }
                lastRows = rows.count
                lastColumns = header.count
                wasTable = true
            }
            else if wasTable
            {
                flips += 1
            }
            for block in blocks
            {
                if case .paragraph(let text) = block { expect(!text.contains("|"), "a paragraph showed \"\(text)\"") }
            }
        }
        expectEqual(flips, 0, "once it is a table it stays one")
        expectEqual(lastRows, 2)
        expectEqual(MarkdownParser.blocks("| Name | Count |"), [.paragraph("| Name | Count |")])
    }

    test("Markdown, streaming: marks that have opened but not closed do not flash on screen")
    {
        expectEqual(MarkdownInline.closeOpenMarks("This is **bol"), "This is **bol**")
        expectEqual(MarkdownInline.closeOpenMarks("This is **bold*"), "This is **bold**")
        expectEqual(MarkdownInline.closeOpenMarks("This is **"), "This is ")
        expectEqual(MarkdownInline.closeOpenMarks("Run `make inst"), "Run `make inst`")
        expectEqual(MarkdownInline.closeOpenMarks("See [the docs](https://exam"), "See the docs")
        expectEqual(MarkdownInline.closeOpenMarks("See [the docs](https://example.com) and **more**"), "See [the docs](https://example.com) and **more**")
        expectEqual(MarkdownInline.closeOpenMarks("2 * 3 = 6 and `a * b`"), "2 * 3 = 6 and `a * b`")
        expectEqual(MarkdownInline.closeOpenMarks("*italic* and plain"), "*italic* and plain")
        expectEqual(MarkdownInline.closeOpenMarks(""), "")
    }

    //About 16,000 characters, roughly 4,000 tokens
    func longReply() -> String
    {
        var text = ""
        var section = 1
        while text.count < 16_000
        {
            text += "## Section \(section)\n\nThis paragraph explains the idea with **bold**, *italics*, `inline code` and a [link](https://example.com/\(section)). "
            text += "It runs on for a while so that it wraps over several lines, the way a model's answer usually does when it is asked to explain something in detail.\n\n"
            text += "1. First step\n   - a nested point\n   - another with `code`\n2. Second step\n3. Third step\n\n"
            text += "```swift\nfunc section\(section)() -> Int\n{\n    let values = [1, 2, 3]\n    return values.reduce(0, +) //Adds them up\n}\n```\n\n"
            text += "| Name | Value | Note |\n|------|------:|------|\n| alpha | \(section) | first |\n| beta | \(section * 2) | second |\n\n"
            text += "> A quoted line to finish section \(section).\n\n\\[\nx_{\(section)} = \\frac{a}{b}\n\\]\n\n---\n\n"
            section += 1
        }
        return text
    }

    test("Markdown, streaming: updating a piece at a time gives the same blocks as reading it whole")
    {
        let whole = longReply()
        var stream = MarkdownStream()
        var position = whole.startIndex
        var step = 0
        var checked = 0
        while position < whole.endIndex
        {
            //Pieces of one to seven characters, like tokens
            let length = 1 + (step * 7 + 3) % 7
            position = whole.index(position, offsetBy: length, limitedBy: whole.endIndex) ?? whole.endIndex
            let soFar = String(whole[..<position])
            stream.update(soFar, streaming: true)
            if step % 37 == 0 || position == whole.endIndex
            {
                expectEqual(stream.blocks, MarkdownParser.blocks(soFar, streaming: true), "after \(soFar.count) characters")
                checked += 1
            }
            step += 1
        }
        stream.update(whole, streaming: false)
        expectEqual(stream.blocks, MarkdownParser.blocks(whole))
        expect(checked > 50, "compared \(checked) times")
        //Text that does not continue the old text starts again
        stream.update("Something else entirely", streaming: true)
        expectEqual(stream.blocks, [.paragraph("Something else entirely")])
    }

    test("Markdown, streaming: the work for a new token does not grow with the length of the reply")
    {
        let whole = longReply()
        var stream = MarkdownStream()
        var position = whole.startIndex
        var worst = 0
        var updates = 0
        let started = Date()
        while position < whole.endIndex
        {
            position = whole.index(position, offsetBy: 4, limitedBy: whole.endIndex) ?? whole.endIndex
            stream.update(String(whole[..<position]), streaming: true)
            worst = max(worst, stream.lastParsedCharacters)
            updates += 1
        }
        let incremental = Date().timeIntervalSince(started)
        expect(worst < 600, "the most text any one update had to read was \(worst) characters of \(whole.count)")
        expect(stream.settledCount > 100, "\(stream.settledCount) blocks settled")

        //Reads everything every time, to compare against
        position = whole.startIndex
        let startedWhole = Date()
        while position < whole.endIndex
        {
            position = whole.index(position, offsetBy: 4, limitedBy: whole.endIndex) ?? whole.endIndex
            _ = MarkdownParser.blocks(String(whole[..<position]), streaming: true)
        }
        let everything = Date().timeIntervalSince(startedWhole)
        print(String(format: "      %d updates of a %d character reply: %.1f ms each when only the end is read, %.1f ms each when all of it is (unoptimised build)",
                     updates, whole.count, incremental / Double(updates) * 1000, everything / Double(updates) * 1000))
        expect(incremental < everything / 3, "reading only the end took \(incremental) s against \(everything) s")
    }
}
