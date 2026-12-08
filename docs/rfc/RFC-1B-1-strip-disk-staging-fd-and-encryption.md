# RFC-1B-1: StripDiskStagingBuffer Unlinked FD + Per-Session Chunked Encryption

- **Status**: Proposed (Phase 1B)
- **Target Component**: `Sources/ImageProcessingKit/StripDiskStagingBuffer.swift`
- **Dependencies**: Apple `CryptoKit`, `Darwin` POSIX FD (`open`, `unlink`, `pwrite`, `pread`, `close`) — zero third-party dependencies.

## 1. Problem Statement

`StripDiskStagingBuffer` currently spills older scrolling-capture strips to named `.rgba` files under `FileManager.default.temporaryDirectory/aircap-scroll-<UUID>` (`0o600` inside a `0o700` staging directory), reads slices via `open(url.path, O_RDONLY)` + `mmap(PROT_READ)`, and deletes the directory in `deinit { purge() }`.

This leaves two privacy and robustness gaps:

1. **Crash / `SIGKILL` / Power-Loss Residue**: If the process terminates abnormally without running `deinit`, named `.rgba` files containing raw plaintext screen pixels remain on disk until the OS cleans `/var/folders/.../T`.
2. **Plaintext & Path-Reopen Exposure**: Even with `0o600` file permissions, plaintext RGBA frames sit on the filesystem and are reopened by path (`open(url.path, O_RDONLY)`) for `makeTailPreviewImage`, `assembleTiles`, `assembleImage`, and `trimEdgeRows`.

## 2. Design

### 2.1 Unlinked Anonymous File Descriptor

1. When spilling begins, create `stagingDirectoryURL` with `0o700` permissions (`ensureStagingDirectory`).
2. For each spilled strip (or coalesced run in `coalesceAndSpill`), open a temporary staging file using:
   ```swift
   let fd = open(fileURL.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
   ```
3. Immediately unlink the directory entry while keeping `fd` open:
   ```swift
   _ = unlink(fileURL.path)
   ```
   (And once all strips in the directory are unlinked, or in `purge()`, remove the empty staging directory.)
4. **Properties**:
   - Zero visible filenames in `/var/folders/...` during scrolling capture.
   - No path-based reopen / TOCTOU window (`Payload.disk` stores the open `fd` wrapper / metadata instead of `URL`).
   - On `SIGKILL`, crash, or abnormal exit, the kernel automatically closes `fd` and reclaims all unlinked inode blocks — **zero disk residue**.

### 2.2 Per-Session Chunked AEAD Encryption (`CryptoKit`)

1. Generate an ephemeral `SymmetricKey(size: .bits256)` and a 16-byte random `sessionSalt` (`Data` via `SecRandomCopyBytes` / `SystemRandomNumberGenerator`) once per `StripDiskStagingBuffer` instance. The key lives strictly in process memory and is discarded on `purge()` / `deinit`.
2. Partition each spilled strip into fixed **256 KB (`262_144` bytes)** plaintext chunks (`chunkSize = 256 * 1024`).
3. Encrypt each chunk independently with `AES.GCM`:
   - **Nonce (12 bytes)**: deterministic per `(stripSeq: UInt64, chunkIndex: UInt32)` (`bigEndian(stripSeq) || bigEndian(chunkIndex)`), guaranteeing uniqueness under the session key without storing per-chunk nonces.
   - **AAD**: `sessionSalt || stripSeq || chunkIndex || chunkPlaintextByteCount`.
   - **On-disk record layout**: fixed stride `chunkRecordSize = chunkSize + 16` (16-byte GCM tag), except the final chunk whose encrypted length is `lastChunkPlaintextLen + 16`.
4. Replace `Payload.disk(URL, byteCount: Int)` with an internal `UnlinkedEncryptedStrip` struct holding:
   - `fd: Int32` (closed once in `purge()` or when trimmed/evicted)
   - `stripSeq: UInt64`
   - `plaintextByteCount: Int`
   - `chunkSize: Int`

### 2.3 Random-Access Slice Reads (`pread`) Without Full-Strip Decryption

`makeTailPreviewImage`, `assembleTiles`, and `trimEdgeRows` call `copyPayloadSlice(payload, byteOffset:byteCount:into:)`. Instead of `mmap` + `memcpy` over plaintext:

1. Compute the inclusive chunk range covering `[byteOffset, byteOffset + byteCount)`:
   - `firstChunk = byteOffset / chunkSize`
   - `lastChunk = (byteOffset + byteCount - 1) / chunkSize`
2. For each `chunkIndex in firstChunk...lastChunk`:
   - Compute disk offset `UInt64(chunkIndex) * UInt64(chunkSize + 16)` and record length `chunkPlaintextLen + 16`.
   - Read encrypted record via `pread(fd, ...)` (thread-safe, does not mutate file offset).
   - Decrypt and verify tag with `AES.GCM.open(sealedBox, using: sessionKey, authenticating: aad)`.
   - Copy only the intersecting subrange into `dst`.
3. Only touched chunks are decrypted (`O(slice)`), preserving low-memory scrolling preview and tiled assembly (`assembleTiles`).

## 3. Performance & Resource Impact

- **Throughput**: Hardware-accelerated `AES.GCM` on Apple Silicon sustains >2 GB/s, adding **<0.15 ms per 256 KB chunk** on spill and **<0.5 ms** for a `makeTailPreviewImage` slice — negligible compared to the 33 ms frame budget and already isolated from the real-time capture callback.
- **FD Budget**: Spilled strips are coalesced in `coalesceAndSpill` (1 FD per coalesced batch, typically 1–5 FDs even for 20,000+ px captures). Add a cap (e.g., pack into a single session backing FD with append offsets if strip count grows) if extreme >50,000 px captures become common.

## 4. Verification Plan

1. **Non-plaintext verification**: Spy/inspect bytes written to the backing FD before unlink (via test hook) to assert high entropy and absence of raw RGBA patterns.
2. **Random-access parity**: Verify `assembleImage`, `assembleTiles`, `makeTailPreviewImage`, `trimTopRows`, `trimBottomRows`, and `blendEdgeRows` across chunk boundaries (e.g. `262_144 ± 17` bytes) match in-memory pixel-for-pixel.
3. **Tamper rejection**: Flip 1 bit in ciphertext/tag and verify `copyPayloadSlice` throws `StripStagingError.diskMapFailed` (tag verification failure).
4. **Crash (`SIGKILL`) zero-residue test**: Spawn a child test process that spills >threshold pixels and terminates with `kill -9`; verify `stagingDirectoryURL` contains zero `.rgba` files.
