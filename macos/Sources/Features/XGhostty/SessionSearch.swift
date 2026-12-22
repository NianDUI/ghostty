#if XGHOSTTY
import Foundation

/// 会话树共享的搜索条件。序号随分组和排序变化，不属于会话名称。
struct SessionSearch: Equatable {
    private let terms: [String]
    var isEmpty: Bool { terms.isEmpty }

    init(_ text: String) {
        var words = text.split(whereSeparator: \.isWhitespace)
        if words.count > 1, let first = words.first, first.last == ".",
           first.count > 1, first.dropLast().allSatisfy(\.isNumber) {
            words.removeFirst()
        }
        terms = words.map(String.init)
    }

    func matches(name: String, host: String? = nil) -> Bool {
        terms.allSatisfy { term in
            name.localizedCaseInsensitiveContains(term) || host?.localizedCaseInsensitiveContains(term) == true
        }
    }
}
#endif
