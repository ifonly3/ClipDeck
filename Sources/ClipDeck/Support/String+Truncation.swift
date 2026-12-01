import Foundation

extension String {
    func truncated(to maximumLength: Int) -> String {
        guard maximumLength > 0 else {
            return ""
        }

        guard let limitIndex = index(startIndex, offsetBy: maximumLength, limitedBy: endIndex),
              limitIndex < endIndex else {
            return self
        }

        guard maximumLength > 1 else {
            return String(self[..<limitIndex])
        }

        let truncationIndex = index(before: limitIndex)
        return String(self[..<truncationIndex]) + "…"
    }
}
