import Foundation

/// 请求代号：新操作或显式作废时自增，异步结果回来先核对代号，
/// 旧的迟到结果不能覆盖/写回新状态。集中放在一处避免各处手写自增和比较。
public struct GenerationCounter: Sendable {
    public private(set) var current: Int

    public init() {
        current = 0
    }

    @discardableResult
    public mutating func next() -> Int {
        current &+= 1
        return current
    }

    public mutating func invalidate() {
        current &+= 1
    }

    public func isCurrent(_ token: Int) -> Bool {
        token == current
    }
}
