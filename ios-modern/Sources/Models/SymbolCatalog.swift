import Foundation

struct ADSymbolItem: Identifiable, Equatable {
    let id: String
    let display: String
    let text: String
    let isPaired: Bool
    let isSmartSequence: Bool
    let caption: String?

    init(
        _ text: String,
        display: String? = nil,
        isPaired: Bool = false,
        isSmartSequence: Bool = false,
        caption: String? = nil
    ) {
        self.id = isSmartSequence ? "smart-seq" : text + (display ?? "")
        self.display = display ?? text
        self.text = text
        self.isPaired = isPaired
        self.isSmartSequence = isSmartSequence
        self.caption = caption
    }
}

enum ADSymbolCatalog {
    /// High-density quick shelf shown inside `编辑台` between keypad and action row.
    static func quickShelf(nextSeq: Int) -> [ADSymbolItem] {
        [
            ADSymbolItem("\(nextSeq). ", display: "\(nextSeq).", isSmartSequence: true, caption: "序号"),
            ADSymbolItem("（）", isPaired: true),
            ADSymbolItem("「」", isPaired: true),
            ADSymbolItem("【】", isPaired: true),
            ADSymbolItem("："),
            ADSymbolItem("、"),
            ADSymbolItem("？"),
            ADSymbolItem("！"),
            ADSymbolItem("()", isPaired: true),
            ADSymbolItem("[]", isPaired: true),
            ADSymbolItem("{}", isPaired: true),
            ADSymbolItem("\"\"", isPaired: true),
        ]
    }

    static func sequenceItems(nextSeq: Int) -> [ADSymbolItem] {
        [
            ADSymbolItem("\(nextSeq). ", display: "\(nextSeq).", isSmartSequence: true, caption: "长按重置"),
            ADSymbolItem("①"),
            ADSymbolItem("②"),
            ADSymbolItem("③"),
            ADSymbolItem("④"),
            ADSymbolItem("⑤"),
            ADSymbolItem("（1）"),
            ADSymbolItem("（2）"),
            ADSymbolItem("（3）"),
            ADSymbolItem("• "),
            ADSymbolItem("- "),
            ADSymbolItem("[ ] ", display: "[ ]"),
        ]
    }

    static let pairedItems: [ADSymbolItem] = [
        ADSymbolItem("（）", isPaired: true),
        ADSymbolItem("「」", isPaired: true),
        ADSymbolItem("【】", isPaired: true),
        ADSymbolItem("《》", isPaired: true),
        ADSymbolItem("()", isPaired: true),
        ADSymbolItem("[]", isPaired: true),
        ADSymbolItem("{}", isPaired: true),
        ADSymbolItem("<>", isPaired: true),
        ADSymbolItem("\"\"", isPaired: true),
        ADSymbolItem("''", isPaired: true),
        ADSymbolItem("``", isPaired: true),
    ]

    static let chinesePunctuationItems: [ADSymbolItem] = [
        ADSymbolItem("，"),
        ADSymbolItem("。"),
        ADSymbolItem("、"),
        ADSymbolItem("："),
        ADSymbolItem("；"),
        ADSymbolItem("？"),
        ADSymbolItem("！"),
        ADSymbolItem("……"),
        ADSymbolItem("——"),
        ADSymbolItem("·"),
    ]

    static let codingSymbolItems: [ADSymbolItem] = [
        ADSymbolItem("/"),
        ADSymbolItem("\\"),
        ADSymbolItem("|"),
        ADSymbolItem("_"),
        ADSymbolItem("-"),
        ADSymbolItem("="),
        ADSymbolItem("->"),
        ADSymbolItem("=>"),
        ADSymbolItem("@"),
        ADSymbolItem("#"),
        ADSymbolItem("$"),
        ADSymbolItem("%"),
        ADSymbolItem("*"),
        ADSymbolItem("&"),
    ]
}
