import Foundation

/// Minimal arbitrary-precision unsigned integer, just enough for SRP-6a.
/// Limbs are little-endian UInt64.
struct BigUInt: Equatable, Comparable, Sendable {
    var limbs: [UInt64]

    init(limbs: [UInt64]) {
        self.limbs = limbs
        normalize()
    }

    init(_ value: UInt64) {
        self.init(limbs: [value])
    }

    /// Big-endian bytes, as used on the wire.
    init(bytes: some Collection<UInt8>) {
        let b = Array(bytes)
        var limbs = [UInt64](repeating: 0, count: (b.count + 7) / 8)
        for (i, byte) in b.reversed().enumerated() {
            limbs[i / 8] |= UInt64(byte) << (8 * UInt64(i % 8))
        }
        self.init(limbs: limbs)
    }

    init?(hex: String) {
        let clean = hex.filter { !$0.isWhitespace }
        var bytes: [UInt8] = []
        var chars = Array(clean)
        if chars.count % 2 == 1 { chars.insert("0", at: 0) }
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let byte = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
            bytes.append(byte)
        }
        self.init(bytes: bytes)
    }

    var isZero: Bool { limbs.isEmpty }

    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 64 + (64 - top.leadingZeroBitCount)
    }

    func bit(_ i: Int) -> Bool {
        let limb = i / 64
        guard limb < limbs.count else { return false }
        return (limbs[limb] >> UInt64(i % 64)) & 1 == 1
    }

    /// Big-endian bytes, left-padded with zeros to `length` when given.
    func bytes(paddedTo length: Int? = nil) -> Data {
        var out: [UInt8] = []
        for limb in limbs.reversed() {
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8(truncatingIfNeeded: limb >> UInt64(shift)))
            }
        }
        if let first = out.firstIndex(where: { $0 != 0 }) {
            out.removeFirst(first)
        } else {
            out = []
        }
        if let length, out.count < length {
            out.insert(contentsOf: [UInt8](repeating: 0, count: length - out.count), at: 0)
        }
        return Data(out)
    }

    private mutating func normalize() {
        while let last = limbs.last, last == 0 { limbs.removeLast() }
    }

    static func < (a: BigUInt, b: BigUInt) -> Bool {
        if a.limbs.count != b.limbs.count { return a.limbs.count < b.limbs.count }
        for i in stride(from: a.limbs.count - 1, through: 0, by: -1) where a.limbs[i] != b.limbs[i] {
            return a.limbs[i] < b.limbs[i]
        }
        return false
    }

    static func + (a: BigUInt, b: BigUInt) -> BigUInt {
        let n = max(a.limbs.count, b.limbs.count)
        var out = [UInt64](repeating: 0, count: n + 1)
        var carry: UInt64 = 0
        for i in 0..<n {
            let x = i < a.limbs.count ? a.limbs[i] : 0
            let y = i < b.limbs.count ? b.limbs[i] : 0
            let (s1, o1) = x.addingReportingOverflow(y)
            let (s2, o2) = s1.addingReportingOverflow(carry)
            out[i] = s2
            carry = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
        out[n] = carry
        return BigUInt(limbs: out)
    }

    /// Requires a >= b.
    static func - (a: BigUInt, b: BigUInt) -> BigUInt {
        precondition(a >= b, "BigUInt subtraction underflow")
        var out = a.limbs
        var borrow: UInt64 = 0
        for i in 0..<out.count {
            let y = i < b.limbs.count ? b.limbs[i] : 0
            let (d1, o1) = out[i].subtractingReportingOverflow(y)
            let (d2, o2) = d1.subtractingReportingOverflow(borrow)
            out[i] = d2
            borrow = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
        return BigUInt(limbs: out)
    }

    static func += (lhs: inout BigUInt, rhs: BigUInt) {
        let sum = lhs + rhs
        lhs = sum
    }

    static func -= (lhs: inout BigUInt, rhs: BigUInt) {
        let diff = lhs - rhs
        lhs = diff
    }

    static func * (a: BigUInt, b: BigUInt) -> BigUInt {
        BigUInt(limbs: multiply(a.limbs, b.limbs))
    }

    static func multiply(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        guard !a.isEmpty, !b.isEmpty else { return [] }
        var out = [UInt64](repeating: 0, count: a.count + b.count)
        out.withUnsafeMutableBufferPointer { o in
            a.withUnsafeBufferPointer { a in
                b.withUnsafeBufferPointer { b in
                    for i in 0..<a.count {
                        var carry: UInt64 = 0
                        let ai = a[i]
                        for j in 0..<b.count {
                            let (hi, lo) = ai.multipliedFullWidth(by: b[j])
                            let (s1, c1) = lo.addingReportingOverflow(o[i + j])
                            let (s2, c2) = s1.addingReportingOverflow(carry)
                            o[i + j] = s2
                            carry = hi &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
                        }
                        o[i + b.count] = carry
                    }
                }
            }
        }
        return out
    }
}

/// Montgomery arithmetic modulo an odd `modulus`. Values in Montgomery form
/// are fixed-width limb arrays of the modulus' length.
struct Montgomery: Sendable {
    let modulus: BigUInt
    private let n: [UInt64]
    private let k: Int
    private let nInverse: UInt64
    private let rSquared: [UInt64]

    init(modulus: BigUInt) {
        precondition(modulus.limbs.first.map { $0 & 1 == 1 } ?? false, "Montgomery needs an odd modulus")
        self.modulus = modulus
        n = modulus.limbs
        k = n.count
        var inv: UInt64 = 1
        for _ in 0..<6 { inv = inv &* (2 &- n[0] &* inv) }
        nInverse = 0 &- inv

        var r = BigUInt(1)
        for _ in 0..<(2 * 64 * k) {
            r += r
            if r >= modulus { r -= modulus }
        }
        rSquared = Montgomery.pad(r.limbs, k)
    }

    private static func pad(_ x: [UInt64], _ count: Int) -> [UInt64] {
        x.count >= count ? x : x + [UInt64](repeating: 0, count: count - x.count)
    }

    /// CIOS Montgomery product a * b * R^-1 mod n, for a, b < n.
    private func mul(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        let k = self.k
        var t = [UInt64](repeating: 0, count: k + 2)
        t.withUnsafeMutableBufferPointer { t in
            a.withUnsafeBufferPointer { a in
                b.withUnsafeBufferPointer { b in
                    n.withUnsafeBufferPointer { n in
                        for i in 0..<k {
                            var carry: UInt64 = 0
                            let ai = a[i]
                            for j in 0..<k {
                                let (hi, lo) = ai.multipliedFullWidth(by: b[j])
                                let (s1, c1) = lo.addingReportingOverflow(t[j])
                                let (s2, c2) = s1.addingReportingOverflow(carry)
                                t[j] = s2
                                carry = hi &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
                            }
                            let (s, c) = t[k].addingReportingOverflow(carry)
                            t[k] = s
                            t[k + 1] = c ? 1 : 0

                            let m = t[0] &* nInverse
                            let (hi0, lo0) = m.multipliedFullWidth(by: n[0])
                            let (_, c0) = lo0.addingReportingOverflow(t[0])
                            carry = hi0 &+ (c0 ? 1 : 0)
                            for j in 1..<k {
                                let (hi, lo) = m.multipliedFullWidth(by: n[j])
                                let (s1, c1) = lo.addingReportingOverflow(t[j])
                                let (s2, c2) = s1.addingReportingOverflow(carry)
                                t[j - 1] = s2
                                carry = hi &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
                            }
                            let (s3, c3) = t[k].addingReportingOverflow(carry)
                            t[k - 1] = s3
                            t[k] = t[k + 1] &+ (c3 ? 1 : 0)
                        }
                    }
                }
            }
        }
        var result = Array(t[0..<k])
        if t[k] != 0 || !Montgomery.less(result, n) {
            var borrow: UInt64 = 0
            for i in 0..<k {
                let (d1, o1) = result[i].subtractingReportingOverflow(n[i])
                let (d2, o2) = d1.subtractingReportingOverflow(borrow)
                result[i] = d2
                borrow = (o1 ? 1 : 0) + (o2 ? 1 : 0)
            }
        }
        return result
    }

    private static func less(_ a: [UInt64], _ b: [UInt64]) -> Bool {
        for i in stride(from: a.count - 1, through: 0, by: -1) where a[i] != b[i] {
            return a[i] < b[i]
        }
        return false
    }

    /// x mod n for any x of up to 2k limbs, written as hi * R + lo.
    func reduce(_ x: BigUInt) -> BigUInt {
        precondition(x.limbs.count <= 2 * k)
        let lo = BigUInt(limbs: reduceLimbs(Array(x.limbs.prefix(k))))
        let hiTimesR = BigUInt(limbs: mul(reduceLimbs(Array(x.limbs.dropFirst(k))), rSquared))
        let sum = lo + hiTimesR
        return sum >= modulus ? sum - modulus : sum
    }

    /// Any x below R: (x * R^2) * R^-1 is below 2n before the final subtraction.
    private func reduceLimbs(_ x: [UInt64]) -> [UInt64] {
        mul(mul(Montgomery.pad(x, k), rSquared), [1] + [UInt64](repeating: 0, count: k - 1))
    }

    func multiply(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        reduce(a * b)
    }

    func power(_ base: BigUInt, _ exponent: BigUInt) -> BigUInt {
        let one = [1] + [UInt64](repeating: 0, count: k - 1)
        let b = mul(Montgomery.pad(reduce(base).limbs, k), rSquared)
        // 4-bit fixed window.
        var table = [mul(one, rSquared)]
        for i in 1..<16 { table.append(mul(table[i - 1], b)) }
        var acc = table[0]
        let windows = (exponent.bitWidth + 3) / 4
        for w in stride(from: windows - 1, through: 0, by: -1) {
            for _ in 0..<4 { acc = mul(acc, acc) }
            var digit = 0
            for bit in 0..<4 where exponent.bit(w * 4 + bit) { digit |= 1 << bit }
            if digit != 0 { acc = mul(acc, table[digit]) }
        }
        return BigUInt(limbs: mul(acc, one))
    }
}
