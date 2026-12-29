import Foundation

struct TempStateDir {
    let url: URL

    init() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "gatefs-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        self.url = url
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
