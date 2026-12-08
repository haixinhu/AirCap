# RFC-1B-1: StripDiskStagingBuffer Single Unlinked Backing FD + Chunked AES-GCM + Reader Lease

- **Status**: Approved for Implementation (Phase 1B-1)
- **Target Component**: `Sources/ImageProcessingKit/StripDiskStagingBuffer.swift`
- **Dependencies**: Apple `CryptoKit`, `Darwin` POSIX FD (`open`, `unlink`, `rmdir`, `pwrite`, `pread`, `fstat`, `close`), `Security` (`SecRandomCopyBytes`) — zero third-party dependencies.

## 1. Problem Statement

`StripDiskStagingBuffer` previously spilled older scrolling-capture strips to named `.rgba` files under `FileManager.default.temporaryDirectory/aircap-scroll-<UUID>` (`0o600` inside a `0o700` staging directory), read slices via `open(url.path, O_RDONLY)` + `mmap(PROT_READ)`, and deleted the directory in `deinit { purge() }`.

This left two privacy and robustness gaps:

1. **Crash / `SIGKILL` / Power-Loss Residue**: If the process terminates abnormally without running `deinit`, named `.rgba` files containing raw plaintext screen pixels remain on disk.
2. **Plaintext & Path-Reopen Exposure**: Plaintext RGBA frames sit on the filesystem and are reopened by path (`open(url.path, O_RDONLY)`), creating unnecessary path/TOCTOU exposure.

## 2. Design

### 2.1 Single Unlinked Backing FD & `baseOffset` / `spillSeq` Rules

Each `StripDiskStagingBuffer` session lazily opens **at most one** anonymous unlinked backing file descriptor (`backingFD: Int32 = -1`) and writes all spilled strips append-only at monotonically advancing `nextWriteOffset: UInt64 = 0`:

1. **Lazy Creation & Immediate Unlink**:
   - Create `stagingDirectoryURL` with `0o700` permissions (`ensureStagingDirectory`).
   - Open `stagingDirectoryURL/session-<UUID>.enc` with `open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)`.
   - **Fail-closed `unlink`**: immediately call `unlink(fileURL.path)` while holding `fd`. If `unlink` fails, immediately `close(fd)`, best-effort remove the file and `stagingDirectoryURL`, keep `backingFD = -1`, and throw `StripStagingError.diskWriteFailed`.
   - Immediately `rmdir(stagingDirectoryURL.path)` after `unlink` succeeds so **zero directory or file residue** exists on the filesystem even during an active capture or on `SIGKILL`.
2. **Coalesced Run & `spillSeq` Allocation Rules**:
   - Replace `Payload.disk(URL, byteCount: Int)` with `Payload.disk(DiskSpan)`:
     - `spillSeq: UInt64`
     - `baseOffset: UInt64`
     - `plaintextByteCount: Int`
     - `encryptedByteCount: UInt64`
     - `chunkPlaintextSize: Int` (default `256 * 1024` bytes)
   - `nextSpillSeq: UInt64` starts at `1` and increments monotonically on every spill attempt; **never reused** within a session.
   - A coalesced run of contiguous memory strips in `coalesceAndSpill` is streamed as one contiguous byte range assigned **one** `spillSeq`, **one** `baseOffset`, and sequential chunk indices `0..<N` (using a single `chunkPlaintextSize` scratch buffer without full-run concatenation).
   - Any strip mutated in memory (`trimEdgeRows`, `appendTailRows`, `blendEdgeRows`, `restoreTailRows`) drops its previous `DiskSpan` and receives a fresh `spillSeq` and `baseOffset` if re-spilled later.
   - If a mid-span `pwrite` fails, `nextWriteOffset` is still advanced past the attempted span so subsequent writes never collide with partial bytes and never reuse `spillSeq`.

### 2.2 Per-Session Chunked AES-GCM Encryption (`CryptoKit`)

1. Generate an ephemeral 256-bit `SymmetricKey(size: .bits256)` and a 16-byte random `sessionSalt` (`SecRandomCopyBytes`) once when opening `backingFD`. Both live strictly in process memory.
2. Partition each spilled span into `chunkPlaintextSize` chunks. For each `chunkIndex`:
   - **Nonce (12 bytes)**: `bigEndian(spillSeq) || bigEndian(UInt32(chunkIndex))`.
   - **AAD (36 bytes)**: `sessionSalt || bigEndian(spillSeq) || bigEndian(UInt32(chunkIndex)) || bigEndian(baseOffset)`.
   - **Record layout at `baseOffset + UInt64(chunkIndex) * UInt64(chunkPlaintextSize + 16)`**: `[ciphertext || 16-byte GCM tag]`.

### 2.3 Random-Access Reads (`pread`), `ReaderLease`, and Terminal `purge()`

1. **Random-Access Decryption (`pread`)**:
   - Replace `mmap` with `pread` over only the chunk range `[firstChunk...lastChunk]` intersecting `[byteOffset, byteOffset + byteCount)`.
   - Only touched chunks are read and decrypted (`O(slice)`).
   - Any `pread` EOF/error or GCM authentication failure throws `StripStagingError.diskMapFailed`.
2. **`ReaderLease` Lifecycle**:
   - Out-of-lock reads (`makeTailPreviewImage`, `assembleImage`, `assembleTiles` via `orderedSpans`) atomically acquire a `ReaderLease(fd, key, sessionSalt)` and increment `activeReaders += 1` (when `.disk` spans exist) under the same `lock.withLock` that snapshots spans, releasing via `defer { releaseReaderLease(lease) }` outside `lock`.
   - `copyPayloadSlice` is pure and never acquires `self.lock`.
   - In-lock reads (`readStripData`) construct a transient `ReaderLease` directly from `state` without incrementing `activeReaders` or re-entering `lock`.
3. **Idempotent Terminal `purge()`**:
   - Sets `isPurged = true`.
   - Clears all strips, thumbnail slices, and provisional queues; zeroes `sessionSalt` and sets `sessionKey = nil`.
   - If `activeReaders == 0`, closes `backingFD` outside `lock` immediately (`backingFD = -1`); if `activeReaders > 0`, sets `fdClosePending = true` so the last releasing `ReaderLease` closes `backingFD` outside `lock` when `activeReaders` reaches `0`.
   - **Post-purge terminal semantics**:
     - All throwing mutators/assemblers (`appendStrip`, `prependStrip`, `stageProvisionalStrip`, `commitProvisionalQueue`, `trimTopRows`, `trimBottomRows`, `appendTailRows`, `blendTailRows`, `blendHeadRows`, `restoreTailRows`, `assembleImage`, `assembleTiles`) throw `StripStagingError.sessionPurged`.
     - `makeThumbnailImage` and `makeTailPreviewImage` return `nil`.
     - `undoLastStrip()` returns `false`.
     - Repeated `purge()` calls are no-op and safe.

## 3. Verification & Measurement Plan

1. **Kernel-level unlinked FD & zero residue**: `fstat(backingFD)` asserts `st_nlink == 0` and `0o600` mode; `stagingDirectoryURL` does not exist on disk during active spill, after `finalizeTiles()`, or after `cancel()`.
2. **Fail-closed `unlink` failure**: injected `unlink` failure closes `fd`, cleans up filesystem entries, keeps `backingFD == -1`, and throws `StripStagingError.diskWriteFailed`.
3. **Encryption at rest & tamper rejection**: raw RGBA patterns are absent from backing FD bytes; flipping 1 bit in ciphertext or GCM tag causes `assembleImage()` to throw `StripStagingError.diskMapFailed`.
4. **Chunk-boundary random-access parity**: verify `chunkSize - rowBytes`, `chunkSize`, and `chunkSize + rowBytes` boundaries across coalesced runs, head+tail strips, `assembleImage`, `assembleTiles`, `makeTailPreviewImage`, `trim*`, `blend*`, `appendTailRows`, and `restoreTailRows`.
5. **Concurrent `purge()` + `ReaderLease` stress & terminal semantics**: deterministic pause before `pread` + concurrent `purge()` + multi-task read/purge stress, verifying deferred FD close and post-purge terminal errors.
6. **Real-world benchmark gate**: measure `ScrollingStitcherTests` and `Scripts/verify-scrolling.sh` P50/P95 latency after implementation (no unmeasured claims).
