import BrewMDMProtocol
import Darwin
import Foundation

/// A private regular file whose contents remain file-backed while assessment
/// and staging inspect them. The downloader owns the pathname lifecycle.
package struct EndpointUpdatePackageFile: Sendable {
    package let url: URL
    package let size: UInt64

    package init(url: URL, size: UInt64) {
        self.url = url
        self.size = size
    }

    package func mappedData() throws -> Data {
        guard url.isFileURL,
              size > 0,
              size <= UInt64(EndpointUpdateLimitsV1.maximumPackageSizeBytes),
              size <= UInt64(Int.max)
        else {
            throw EndpointUpdatePackageDownloadError.rejected
        }
        let component = url.lastPathComponent
        guard !component.isEmpty,
              component != ".",
              component != "..",
              !component.utf8.contains(0x2F),
              let directory = canonicalDirectory(url.deletingLastPathComponent().path)
        else {
            throw EndpointUpdatePackageDownloadError.rejected
        }
        let descriptor = open(
            directory + "/" + component,
            O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY
        )
        guard descriptor >= 0 else {
            throw EndpointUpdatePackageDownloadError.rejected
        }
        defer { _ = close(descriptor) }

        var status = stat()
        guard fstat(descriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == geteuid(),
              (status.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRUSR | S_IWUSR,
              status.st_nlink == 1,
              status.st_size >= 0,
              UInt64(status.st_size) == size
        else {
            throw EndpointUpdatePackageDownloadError.rejected
        }

        let count = Int(size)
        guard let address = mmap(nil, count, PROT_READ, MAP_PRIVATE, descriptor, 0),
              address != MAP_FAILED
        else {
            throw EndpointUpdatePackageDownloadError.rejected
        }
        return Data(
            bytesNoCopy: address,
            count: count,
            deallocator: .custom { pointer, length in
                _ = munmap(pointer, length)
            }
        )
    }


    private func canonicalDirectory(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buffer) != nil,
              let end = buffer.firstIndex(of: 0)
        else { return nil }
        return String(decoding: buffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
