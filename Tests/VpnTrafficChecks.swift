import Foundation

/// 校验 `subscription-userinfo` 响应头解析：真实机场样例、不限量、到期时间、异常输入。
@main
struct VpnTrafficChecks {
    static func main() {
        // 真实响应（UA: Clash 才返回），expire 为空表示没有到期时间。
        let real = "upload=22792422585; download=43445060234; total=1387949889624; expire="
        let info = try! VpnTrafficInfo.parse(userInfo: real)
        precondition(info.totalBytes == 1_387_949_889_624)
        precondition(info.usedBytes == 22_792_422_585 + 43_445_060_234)
        precondition(abs((info.remainingGB ?? 0) - 1230.9) < 1.0)
        precondition(info.expiresAt == nil)
        precondition(VpnTrafficInfo.format(gb: 1230.94) == "1,230.94")

        // total=0 视作不限量；只有已用流量。
        let unlimited = try! VpnTrafficInfo.parse(userInfo: "upload=1024; download=2048; total=0; expire=0")
        precondition(unlimited.unlimited)
        precondition(unlimited.remainingGB == nil)
        precondition(abs(unlimited.usedGB - 3.0 / 1_048_576.0) < 1e-9)

        // 秒级与毫秒级到期时间都能解析。
        let seconds = try! VpnTrafficInfo.parse(userInfo: "total=1073741824; upload=0; download=0; expire=1764547200")
        precondition(seconds.expiresAt?.timeIntervalSince1970 == 1_764_547_200)
        let milliseconds = try! VpnTrafficInfo.parse(userInfo: "total=1073741824; upload=0; download=0; expire=1764547200000")
        precondition(milliseconds.expiresAt?.timeIntervalSince1970 == 1_764_547_200)

        // 已用超过总量时剩余封顶到 0，不出现负值。
        let over = try! VpnTrafficInfo.parse(userInfo: "total=100; upload=80; download=80; expire=")
        precondition(over.remainingGB == 0)

        // 缺少流量字段 / 数值异常要抛错，而不是显示 0。
        for broken in ["", "expire=1764547200", "total=abc; upload=1; download=1"] {
            do {
                _ = try VpnTrafficInfo.parse(userInfo: broken)
                preconditionFailure("应当抛错：\(broken)")
            } catch {
                precondition(error is VpnTrafficError)
            }
        }

        // 容错：字段带空格、引号、大小写。
        let messy = try! VpnTrafficInfo.parse(userInfo: " TOTAL = \"2048\" ; Upload=1024;download=1024;_expire=1")
        precondition(messy.totalBytes == 2048)
        precondition(messy.expiresAt == nil)

        print("订阅流量头解析、不限量、到期时间与异常输入核对通过。")
    }
}
