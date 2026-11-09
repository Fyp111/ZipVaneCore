import Testing

@testable import ZipVaneCore

/// 超长条目名不能把弹窗撑爆：错误文案里的外部来源字符串都要截断。
struct TextClampTests {

    @Test("短名原样返回")
    func shortNamePassesThrough() {
        #expect(TextClamp.name("a.zip") == "a.zip")
        #expect(TextClamp.name("") == "")
    }

    @Test("超长名截成前段…后段，且不超过上限加省略号")
    func longNameIsClamped() {
        let hostile = String(repeating: "x", count: 250) + ".zip"
        let clamped = TextClamp.name(hostile)
        #expect(clamped.count <= 65)
        #expect(clamped.contains("…"))
        #expect(clamped.hasSuffix(".zip"))
        // 首尾都保留：前缀是语义、后缀是扩展名。
        #expect(clamped.hasPrefix("xxxxxx"))
    }

    @Test("极限上限以下不截断")
    func atLimitIsUnchanged() {
        let name = String(repeating: "名", count: 64)
        #expect(TextClamp.name(name) == name)
    }
}
