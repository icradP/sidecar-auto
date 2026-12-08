import Foundation

/// 只够做 Diffie-Hellman 的无符号大整数：乘法、取模（Knuth 算法 D）、模幂。
/// limbs 为小端 UInt32 数组，末尾不留 0。
struct BigUInt: Equatable {
    var limbs: [UInt32]

    init(limbs: [UInt32]) {
        self.limbs = limbs
        normalize()
    }

    /// 大端字节
    init(bytes: [UInt8]) {
        var out: [UInt32] = []
        out.reserveCapacity(bytes.count / 4 + 1)
        var i = bytes.count
        while i > 0 {
            var w: UInt32 = 0
            let lo = max(0, i - 4)
            for b in bytes[lo..<i] { w = (w << 8) | UInt32(b) }
            out.append(w)
            i = lo
        }
        self.init(limbs: out)
    }

    init(_ v: UInt32) { self.init(limbs: [v]) }

    var isZero: Bool { limbs.isEmpty }

    /// 大端字节，左侧补零到 length
    func bytes(length: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: max(length, limbs.count * 4))
        var pos = out.count - 1
        for w in limbs {
            for k in 0..<4 {
                out[pos] = UInt8(truncatingIfNeeded: w >> (8 * UInt32(k)))
                pos -= 1
            }
        }
        if out.count > length { out.removeFirst(out.count - length) }
        return out
    }

    private mutating func normalize() {
        while let last = limbs.last, last == 0 { limbs.removeLast() }
    }

    static func multiply(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        if a.isZero || b.isZero { return BigUInt(limbs: []) }
        var r = [UInt32](repeating: 0, count: a.limbs.count + b.limbs.count)
        for i in 0..<a.limbs.count {
            var carry: UInt64 = 0
            let ai = UInt64(a.limbs[i])
            for j in 0..<b.limbs.count {
                let t = ai * UInt64(b.limbs[j]) + UInt64(r[i + j]) + carry
                r[i + j] = UInt32(truncatingIfNeeded: t)
                carry = t >> 32
            }
            r[i + b.limbs.count] = UInt32(truncatingIfNeeded: carry)
        }
        return BigUInt(limbs: r)
    }

    static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        if a.count != b.count { return a.count < b.count ? -1 : 1 }
        for i in stride(from: a.count - 1, through: 0, by: -1) where a[i] != b[i] {
            return a[i] < b[i] ? -1 : 1
        }
        return 0
    }

    /// a mod m（m 非零）
    static func mod(_ a: BigUInt, _ m: BigUInt) -> BigUInt {
        precondition(!m.isZero, "除数为零")
        let u = a.limbs, v = m.limbs
        if compare(u, v) < 0 { return a }
        let n = v.count
        if n == 1 {
            var rem: UInt64 = 0
            let d = UInt64(v[0])
            for i in stride(from: u.count - 1, through: 0, by: -1) {
                rem = ((rem << 32) | UInt64(u[i])) % d
            }
            return BigUInt(limbs: [UInt32(rem)])
        }
        let mLen = u.count - n
        let s = UInt32(v[n - 1].leadingZeroBitCount)
        var vn = [UInt32](repeating: 0, count: n)
        var un = [UInt32](repeating: 0, count: u.count + 1)
        if s > 0 {
            for i in stride(from: n - 1, to: 0, by: -1) { vn[i] = (v[i] << s) | (v[i - 1] >> (32 - s)) }
            vn[0] = v[0] << s
            un[u.count] = u[u.count - 1] >> (32 - s)
            for i in stride(from: u.count - 1, to: 0, by: -1) { un[i] = (u[i] << s) | (u[i - 1] >> (32 - s)) }
            un[0] = u[0] << s
        } else {
            for i in 0..<n { vn[i] = v[i] }
            for i in 0..<u.count { un[i] = u[i] }
        }
        let base: UInt64 = 1 << 32
        for j in stride(from: mLen, through: 0, by: -1) {
            let num = (UInt64(un[j + n]) << 32) | UInt64(un[j + n - 1])
            var qhat = num / UInt64(vn[n - 1])
            var rhat = num % UInt64(vn[n - 1])
            while qhat >= base || qhat * UInt64(vn[n - 2]) > ((rhat << 32) | UInt64(un[j + n - 2])) {
                qhat -= 1
                rhat += UInt64(vn[n - 1])
                if rhat >= base { break }
            }
            var k: Int64 = 0
            for i in 0..<n {
                let p = qhat * UInt64(vn[i])
                let t = Int64(un[i + j]) - k - Int64(p & 0xFFFF_FFFF)
                un[i + j] = UInt32(truncatingIfNeeded: t)
                k = Int64(p >> 32) - (t >> 32)
            }
            let t = Int64(un[j + n]) - k
            un[j + n] = UInt32(truncatingIfNeeded: t)
            if t < 0 {
                var c: UInt64 = 0
                for i in 0..<n {
                    let sum = UInt64(un[i + j]) + UInt64(vn[i]) + c
                    un[i + j] = UInt32(truncatingIfNeeded: sum)
                    c = sum >> 32
                }
                un[j + n] = un[j + n] &+ UInt32(truncatingIfNeeded: c)
            }
        }
        var r = [UInt32](repeating: 0, count: n)
        if s > 0 {
            for i in 0..<n { r[i] = (un[i] >> s) | (un[i + 1] << (32 - s)) }
        } else {
            for i in 0..<n { r[i] = un[i] }
        }
        return BigUInt(limbs: r)
    }

    static func modPow(_ base: BigUInt, _ exp: BigUInt, _ m: BigUInt) -> BigUInt {
        var result = BigUInt(1)
        let b = mod(base, m)
        for i in stride(from: exp.limbs.count - 1, through: 0, by: -1) {
            let w = exp.limbs[i]
            for bit in stride(from: 31, through: 0, by: -1) {
                result = mod(multiply(result, result), m)
                if (w >> UInt32(bit)) & 1 == 1 {
                    result = mod(multiply(result, b), m)
                }
            }
        }
        return mod(result, m)
    }
}
