import Foundation

struct IPv4Address: Sendable {
    let octets: (UInt8, UInt8, UInt8, UInt8)

    init?(_ value: String) {
        let utf8 = value.utf8
        let count = utf8.count
        guard count >= 7, count <= 15 else { return nil }

        var o0: UInt8 = 0
        var o1: UInt8 = 0
        var o2: UInt8 = 0
        var o3: UInt8 = 0
        var octetIndex = 0
        var current = 0
        var digitCount = 0

        for byte in utf8 {
            if byte == 46 {
                guard digitCount > 0, octetIndex < 3 else { return nil }
                switch octetIndex {
                case 0: o0 = UInt8(current)
                case 1: o1 = UInt8(current)
                default: o2 = UInt8(current)
                }
                octetIndex += 1
                current = 0
                digitCount = 0
            } else if byte >= 48, byte <= 57 {
                if digitCount == 1, current == 0 { return nil }
                current = current * 10 + Int(byte - 48)
                if current > 255 { return nil }
                digitCount += 1
            } else {
                return nil
            }
        }

        guard octetIndex == 3, digitCount > 0 else { return nil }
        o3 = UInt8(current)
        self.octets = (o0, o1, o2, o3)
    }

    init(_ first: UInt8, _ second: UInt8, _ third: UInt8, _ fourth: UInt8) {
        octets = (first, second, third, fourth)
    }

    var isPublic: Bool {
        switch (octets.0, octets.1) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168), (172, 16...31), (100, 64...127), (224...255, _):
            return false
        default:
            return true
        }
    }
}
