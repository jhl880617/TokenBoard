import Foundation

// 仅在测试进程内注册自定义协议，模拟不同大小、交错到达的图片数据。
private final class ChunkedFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == "tbfixture"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    static func bytes(_ index: Int) -> Data {
        Data(repeating: UInt8(index), count: 80_000 + index * 128)
    }

    override func startLoading() {
        let url = request.url!
        let data = Self.bytes(Int(url.lastPathComponent)!)
        let response = URLResponse(url: url, mimeType: "image/jpeg", expectedContentLength: data.count,
                                   textEncodingName: nil)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for offset in stride(from: 0, to: data.count, by: 2048) {
            client?.urlProtocol(self, didLoad: data.subdata(in: offset..<min(offset + 2048, data.count)))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
struct StreamingHTTPDownloadChecks {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChunkedFixture.self]
        let downloader = StreamingHTTPDownloader(configuration: config)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<64 {
                group.addTask {
                    let url = URL(string: "tbfixture://images/\(index)")!
                    let (data, response) = try await downloader.fetch(request: URLRequest(url: url))
                    precondition(response.url == url && data == ChunkedFixture.bytes(index))
                }
            }
            try await group.waitForAll()
        }
        print("64 路并发下载响应与分块数据逐字节校验通过")
    }
}
