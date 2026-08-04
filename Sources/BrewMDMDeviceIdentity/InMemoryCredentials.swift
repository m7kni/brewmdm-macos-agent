import BrewMDMProtocol
import Darwin
import Foundation

public final class DeviceClaimSecret: CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable, @unchecked Sendable
{
    private let storage: SecretBytes

    public init(bytes: Data) throws {
        guard bytes.count == DeviceAuthenticationV2Limits.credentialBytes else {
            throw DeviceIdentityError.invalidCredential
        }
        storage = SecretBytes(bytes: bytes)
    }

    public func withUnsafeBytes<Result>(
        _ body: (UnsafeRawBufferPointer) throws -> Result
    ) rethrows -> Result {
        try storage.withUnsafeBytes(body)
    }

    public var description: String { "DeviceClaimSecret(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["value": "<redacted>"], displayStyle: .class)
    }
}

public final class DeviceSessionCredential: CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable, @unchecked Sendable
{
    private let storage: SecretBytes

    public init(bytes: Data) throws {
        guard bytes.count == DeviceAuthenticationV2Limits.credentialBytes else {
            throw DeviceIdentityError.invalidCredential
        }
        storage = SecretBytes(bytes: bytes)
    }

    public func withUnsafeBytes<Result>(
        _ body: (UnsafeRawBufferPointer) throws -> Result
    ) rethrows -> Result {
        try storage.withUnsafeBytes(body)
    }

    public var description: String { "DeviceSessionCredential(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["value": "<redacted>"], displayStyle: .class)
    }
}

final class SecretBytes: @unchecked Sendable {
    private let pointer: UnsafeMutableRawPointer
    private let count: Int
    private let deallocationObserver: ((UnsafeRawBufferPointer) -> Void)?

    init(
        bytes: Data,
        deallocationObserver: ((UnsafeRawBufferPointer) -> Void)? = nil
    ) {
        count = bytes.count
        pointer = UnsafeMutableRawPointer.allocate(
            byteCount: bytes.count,
            alignment: MemoryLayout<UInt8>.alignment
        )
        self.deallocationObserver = deallocationObserver
        bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: pointer, count: count))
    }

    deinit {
        _ = memset_s(pointer, count, 0, count)
        deallocationObserver?(UnsafeRawBufferPointer(start: pointer, count: count))
        pointer.deallocate()
    }

    func withUnsafeBytes<Result>(
        _ body: (UnsafeRawBufferPointer) throws -> Result
    ) rethrows -> Result {
        try body(UnsafeRawBufferPointer(start: pointer, count: count))
    }
}
