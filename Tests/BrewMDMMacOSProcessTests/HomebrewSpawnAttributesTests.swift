import Darwin
import Testing
@testable import BrewMDMMacOSProcess

@Test("spawn attributes create a new process group and close unrelated descriptors")
func spawnAttributesCreateAProcessGroupAndCloseUnrelatedDescriptors() throws {
    try HomebrewSpawnAttributes.withConfigured { attributes in
        var flags: Int16 = 0
        var processGroup: pid_t = -1

        #expect(posix_spawnattr_getflags(&attributes, &flags) == 0)
        #expect(posix_spawnattr_getpgroup(&attributes, &processGroup) == 0)
        #expect(flags & Int16(POSIX_SPAWN_SETPGROUP) != 0)
        #expect(flags & Int16(POSIX_SPAWN_CLOEXEC_DEFAULT) != 0)
        #expect(processGroup == 0)
    }
}

@Test("spawn attributes prevent an unrelated parent descriptor from reaching the child")
func spawnAttributesPreventUnrelatedDescriptorInheritance() throws {
    let sentinelDescriptor = open("/dev/null", O_RDONLY)
    #expect(sentinelDescriptor >= 0)
    guard sentinelDescriptor >= 0 else { return }
    defer { close(sentinelDescriptor) }
    #expect(fcntl(sentinelDescriptor, F_SETFD, 0) == 0)

    var fileActions: posix_spawn_file_actions_t?
    #expect(posix_spawn_file_actions_init(&fileActions) == 0)
    defer { posix_spawn_file_actions_destroy(&fileActions) }
    #expect(
        posix_spawn_file_actions_addopen(
            &fileActions,
            STDIN_FILENO,
            "/dev/null",
            O_RDONLY,
            0
        ) == 0
    )
    #expect(
        posix_spawn_file_actions_addopen(
            &fileActions,
            STDOUT_FILENO,
            "/dev/null",
            O_WRONLY,
            0
        ) == 0
    )
    #expect(
        posix_spawn_file_actions_addopen(
            &fileActions,
            STDERR_FILENO,
            "/dev/null",
            O_WRONLY,
            0
        ) == 0
    )

    let arguments = [
        "/bin/sh",
        "-c",
        "test ! -e /dev/fd/\(sentinelDescriptor)",
    ]
    var processIdentifier: pid_t = 0
    let spawnResult = try HomebrewSpawnAttributes.withConfigured { attributes in
        withMutableCStringArray(arguments) { argumentPointers in
            withMutableCStringArray(["PATH=/usr/bin:/bin"]) { environmentPointers in
                posix_spawn(
                    &processIdentifier,
                    "/bin/sh",
                    &fileActions,
                    &attributes,
                    argumentPointers,
                    environmentPointers
                )
            }
        }
    }
    #expect(spawnResult == 0)
    guard spawnResult == 0 else { return }

    var status: Int32 = 0
    var waitResult: pid_t
    repeat {
        waitResult = waitpid(processIdentifier, &status, 0)
    } while waitResult < 0 && errno == EINTR
    #expect(waitResult == processIdentifier)
    #expect(status & 0x7f == 0)
    #expect((status >> 8) & 0xff == 0)
}

private func withMutableCStringArray<Result>(
    _ strings: [String],
    body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Result
) -> Result {
    let pointers = strings.map { strdup($0) }
    defer { pointers.forEach { free($0) } }
    var mutablePointers = pointers + [nil]
    return mutablePointers.withUnsafeMutableBufferPointer { buffer in
        body(buffer.baseAddress!)
    }
}
