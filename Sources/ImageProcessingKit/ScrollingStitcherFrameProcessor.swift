import CoreFoundationKit
import Foundation

extension ScrollingStitcher {
    // MARK: - Core Frame Processing Pipeline

    nonisolated func processRawFrame(
        _ ptr: UnsafeRawPointer,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        isBGRA: Bool,
        hadBackpressureDrop: Bool
    ) throws -> ScrollingStitchProgress {
        let ptrBox = UncheckedRawPtr(raw: ptr)
        return try processLock.withLock {
            let ptr = ptrBox.raw
            let geom = makeGeometry(width: width, height: height)

            let snapshot = try stateLock.withLock { state -> (isFirst: Bool, anchor: AnchorFrame, recent: [AnchorFrame], minY: Int, maxY: Int, pTop: Int, pBot: Int, tStreak: Int, bStreak: Int, oTopStreak: Int, oBotStreak: Int, isProv: Bool, provTop: Int, provBot: Int, staging: StripDiskStagingBuffer, hH: Int, fH: Int, d1: Int?, d2: Int?) in
                if state.staging == nil {
                    let initialRGBA = try extractRGBASlice(from: ptrBox.raw, isBGRA: isBGRA, width: width, startRow: 0, rowCount: height, bytesPerRow: bytesPerRow)
                    let buf = StripDiskStagingBuffer(
                        width: width,
                        spillThresholdPixels: config.spillThresholdPixels,
                        highWatermarkBytes: config.highWatermarkBytes,
                        lowWatermarkBytes: config.lowWatermarkBytes
                    )
                    buf.onFailure = { [weak self] error in
                        self?.reportError(error)
                    }
                    try buf.appendStrip(rgbaPixels: initialRGBA, height: height)
                    fillProbeGrid(ptr: ptrBox.raw, bytesPerRow: bytesPerRow, geom: geom, dst: &scratch.curProbeGrid)
                    extractFeatures(ptr: ptrBox.raw, bytesPerRow: bytesPerRow, isBGRA: isBGRA, geom: geom)
                    let first = AnchorFrame(originY: 0, fullResSamples: scratch.curFullResSamples, ds2Luma: scratch.curDS2Luma, probeGrid: scratch.curProbeGrid, col4Energies: scratch.curCol4Energies)
                    state.width = width
                    state.height = height
                    state.staging = buf
                    state.viewportY = 0
                    state.capturedMinY = 0
                    state.capturedMaxY = height
                    state.currentAnchor = first
                    state.recentAnchors = [first]
                    state.safeTop = 0
                    state.safeBottom = height
                    state.persistentSafeTop = 0
                    state.persistentSafeBottom = height
                    state.opaqueTopStreak = 0
                    state.opaqueBottomStreak = 0
                    state.relaxTopStreak = 0
                    state.relaxBottomStreak = 0
                    state.pendingSubStrideDeltaY = nil
                    state.subStrideStillCount = 0
                    state.lastConfidence = 1.0
                    state.isPaused = false
                    state.consecutiveMissCount = 0
                    state.rollbackStreak = 0
                    return (true, first, [first], 0, height, 0, height, 0, 0, 0, 0, false, 0, height, buf, 0, 0, nil, nil)
                }
                guard state.width == width, state.height == height, let curAnchor = state.currentAnchor, let buf = state.staging else {
                    throw ScrollingStitchError.dimensionMismatch
                }
                return (false, curAnchor, state.recentAnchors, state.capturedMinY, state.capturedMaxY, state.persistentSafeTop, state.persistentSafeBottom, state.topResidualStreak, state.bottomResidualStreak, state.opaqueTopStreak, state.opaqueBottomStreak, state.isProvisional, state.provisionalSafeTop, state.provisionalSafeBottom, buf, state.pendingHeaderHeight, state.pendingFooterHeight, state.prevDeltaY1, state.prevDeltaY2)
            }

            if snapshot.isFirst { return stateLock.withLock { makeProgress(state: $0, status: .initialized, confidence: 1.0) } }

            let totalWithPending = snapshot.hH + snapshot.staging.totalHeight + snapshot.fH
            if totalWithPending >= config.maxOutputHeightPixels {
                return stateLock.withLock { makeProgress(state: $0, status: .heightLimitReached(totalHeight: totalWithPending), confidence: $0.lastConfidence) }
            }

            // 1. Sub-millisecond stationary probe
            fillProbeGrid(ptr: ptr, bytesPerRow: bytesPerRow, geom: geom, dst: &scratch.curProbeGrid)
            if isProbeGridStationary(prev: snapshot.anchor.probeGrid, cur: scratch.curProbeGrid) {
                return stateLock.withLock {
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak = 0
                    $0.isPaused = false
                    return makeProgress(state: $0, status: .stationary, confidence: $0.lastConfidence)
                }
            }

            // 2. Extract 60-col full-res strip + anti-aliased 2D ds2/ds4 pyramid + 5-col 1D gradient energies
            extractFeatures(ptr: ptr, bytesPerRow: bytesPerRow, isBGRA: isBGRA, geom: geom)

            // 3. Sparse 128-row motion confirmation
            if isSparseRowsStationary(prevSamples: snapshot.anchor.fullResSamples, curSamples: scratch.curFullResSamples, height: height) {
                return stateLock.withLock {
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak = 0
                    $0.isPaused = false
                    return makeProgress(state: $0, status: .stationary, confidence: $0.lastConfidence)
                }
            }

            // 4. Provisional safe-band validation / delayed-commit promotion or rollback
            var effectivePersistentTop = snapshot.pTop, effectivePersistentBottom = snapshot.pBot
            var activeAnchor = snapshot.anchor, activeMinY = snapshot.minY, activeMaxY = snapshot.maxY

            if snapshot.isProv {
                let provRes = registerAgainstAnchor(anchor: snapshot.anchor, geom: geom, safeTop: snapshot.provTop, safeBottom: snapshot.provBot)
                let provBackpressureGate = !hadBackpressureDrop
                    || Self.passesBackpressureDropGate(provRes, safeHeight: snapshot.provBot - snapshot.provTop)
                let provValid = !provRes.isAmbiguousPeriodic && provRes.confidence >= 0.84 && (provRes.p60AlignedMAD <= 6.0 || (provRes.confidence >= 0.97 && provRes.p25AlignedMAD <= 4.0)) && provBackpressureGate
                if provValid {
                    try snapshot.staging.commitProvisionalQueue()
                    effectivePersistentTop = snapshot.provTop
                    effectivePersistentBottom = snapshot.provBot
                    let pt = effectivePersistentTop, pb = effectivePersistentBottom
                    stateLock.withLock {
                        $0.persistentSafeTop = pt
                        $0.persistentSafeBottom = pb
                        $0.safeTop = pt
                        $0.safeBottom = pb
                        $0.isProvisional = false
                        $0.provisionalSnapshot = nil
                        $0.telemetry.provisionalPromotions += 1
                    }
                } else {
                    snapshot.staging.discardProvisionalQueue()
                    if let restored = stateLock.withLock({ state -> AnchorFrame? in
                        defer {
                            state.isProvisional = false
                            state.provisionalSnapshot = nil
                            state.telemetry.provisionalRollbacks += 1
                        }
                        guard let snap = state.provisionalSnapshot else { return nil }
                        state.viewportY = snap.viewportY
                        state.capturedMinY = snap.capturedMinY
                        state.capturedMaxY = snap.capturedMaxY
                        state.currentAnchor = snap.currentAnchor
                        state.recentAnchors = snap.recentAnchors
                        state.safeTop = snap.safeTop
                        state.safeBottom = snap.safeBottom
                        state.persistentSafeTop = snap.persistentSafeTop
                        state.persistentSafeBottom = snap.persistentSafeBottom
                        state.pendingHeaderRGBA = snap.pendingHeaderRGBA
                        state.pendingHeaderHeight = snap.pendingHeaderHeight
                        state.pendingFooterRGBA = snap.pendingFooterRGBA
                        state.pendingFooterHeight = snap.pendingFooterHeight
                        return snap.currentAnchor
                    }) {
                        activeAnchor = restored
                        (activeMinY, activeMaxY, effectivePersistentTop, effectivePersistentBottom) = stateLock.withLock { ($0.capturedMinY, $0.capturedMaxY, $0.persistentSafeTop, $0.persistentSafeBottom) }
                    }
                }
            }

            let (opaqueTop, opaqueBottom) = detectOpaqueSafeBand(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, height: height)
            let minSafeBandH = max(48, Int(Double(height) * 0.50))
            var candidateTop = max(effectivePersistentTop, opaqueTop)
            var candidateBottom = min(effectivePersistentBottom, opaqueBottom)
            if candidateBottom - candidateTop < minSafeBandH {
                candidateTop = effectivePersistentTop
                candidateBottom = effectivePersistentBottom
            }
            let safeHeight = candidateBottom - candidateTop
            guard safeHeight >= 32 else {
                return try handleRegistrationMiss(
                    primaryRes: RegistrationResult(deltaY: 0, confidence: 0, p25AlignedMAD: 999, p60AlignedMAD: 999, isAmbiguousPeriodic: false, residualsReadyForDeltaY: false, coarseSearchMs: 0),
                    activeAnchor: activeAnchor, recentAnchors: snapshot.recent, curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA,
                    geom: geom, safeTop: effectivePersistentTop, safeBottom: effectivePersistentBottom, staging: snapshot.staging, hadBackpressureDrop: hadBackpressureDrop
                )
            }

            if isSparseRowsStationary(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, height: height) {
                return stateLock.withLock {
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak = 0
                    $0.isPaused = false
                    return makeProgress(state: $0, status: .stationary, confidence: $0.lastConfidence)
                }
            }

            // 5. Resilient low-texture energy gate
            if !hasSufficientTexture(samples: scratch.curFullResSamples, height: height, yStart: candidateTop, yEnd: candidateBottom) {
                return stateLock.withLock { makeProgress(state: $0, status: .lowTexture, confidence: $0.lastConfidence) }
            }

            // 6. Shadow Mode 2nd-order velocity prediction (telemetry only)
            let maxAllowedStep = Int(Double(safeHeight) * 0.86)
            let normalMaxStep = Int(Double(safeHeight) * 0.78)
            var predictedDeltaY: Int?
            if let d1 = snapshot.d1, let d2 = snapshot.d2 {
                predictedDeltaY = max(-maxAllowedStep, min(maxAllowedStep, d1 + (d1 - d2) / 2))
            }

            // 7. Coarse-to-fine registration + pixel verification
            let primaryRes = registerAgainstAnchor(anchor: activeAnchor, geom: geom, safeTop: candidateTop, safeBottom: candidateBottom, hintDeltaY: snapshot.d1)

            if (primaryRes.confidence < config.minConfidence || primaryRes.p60AlignedMAD > config.maxAlignedPixelMAD || primaryRes.isAmbiguousPeriodic),
               (candidateTop > effectivePersistentTop || candidateBottom < effectivePersistentBottom) {
                let zeroCheck = verifyZeroShiftDirect(anchor: activeAnchor, safeTop: effectivePersistentTop, safeBottom: effectivePersistentBottom)
                if zeroCheck.confidence >= config.minConfidence && zeroCheck.p60MAD <= config.maxAlignedPixelMAD {
                    return stateLock.withLock {
                        $0.lastConfidence = zeroCheck.confidence
                        $0.consecutiveMissCount = 0
                        $0.rollbackStreak = 0
                        $0.isPaused = false
                        return makeProgress(state: $0, status: .stationary, confidence: zeroCheck.confidence)
                    }
                }
            }

            let standardPassedPixelGate = (primaryRes.p60AlignedMAD <= config.maxAlignedPixelMAD && (primaryRes.confidence >= 0.76 || primaryRes.p60AlignedMAD <= 4.0))
                || (primaryRes.confidence >= 0.97 && primaryRes.p25AlignedMAD <= 4.0)
            let passedLazySwapGate = !hadBackpressureDrop
                && !primaryRes.isAmbiguousPeriodic
                && primaryRes.inlierFraction >= 0.40
                && primaryRes.inlierCount >= 64
                && primaryRes.inlierZNCC >= 0.96
                && primaryRes.inlierFullColMAD <= 1.2
                && primaryRes.p25AlignedMAD <= 2.5
                && primaryRes.outlierBandCount <= 2
                && primaryRes.textInlierFraction >= 0.45
                && (primaryRes.secondPeakInlierFullColMAD - primaryRes.inlierFullColMAD >= 0.25
                    || primaryRes.inlierZNCC - primaryRes.secondPeakInlierZNCC >= 0.01
                    || primaryRes.textInlierFraction - primaryRes.secondPeakTextInlierFraction >= 0.15
                    || primaryRes.inlierFraction - primaryRes.secondPeakInlierFraction >= 0.12
                    || (primaryRes.inlierFullColMAD <= 0.05
                        && primaryRes.inlierCount >= max(240, Int(Double(primaryRes.secondPeakInlierCount) * 1.5))))
            let effectiveConfidence = passedLazySwapGate ? max(primaryRes.confidence, primaryRes.inlierZNCC) : primaryRes.confidence
            let passedPixelGate = standardPassedPixelGate || passedLazySwapGate
            let wideStepAllowed = abs(primaryRes.deltaY) <= normalMaxStep
                || (abs(primaryRes.deltaY) <= maxAllowedStep && effectiveConfidence >= 0.88 && (primaryRes.p60AlignedMAD <= 5.0 || passedLazySwapGate))
            let passedBackpressureGate = !hadBackpressureDrop
                || Self.passesBackpressureDropGate(primaryRes, safeHeight: safeHeight)
            if !primaryRes.isAmbiguousPeriodic, effectiveConfidence >= config.minConfidence, passedPixelGate, wideStepAllowed, passedBackpressureGate {
                if let pred = predictedDeltaY, abs(primaryRes.deltaY) > 2 {
                    stateLock.withLock {
                        $0.telemetry.predictionAttempts += 1
                        if abs(pred - primaryRes.deltaY) <= 24 {
                            $0.telemetry.predictionHits += 1
                            $0.telemetry.estimatedSavedMs += primaryRes.coarseSearchMs
                        } else {
                            $0.telemetry.predictionFallbacks += 1
                        }
                    }
                }
                if !config.allowBidirectional && primaryRes.deltaY < -2 {
                    return stateLock.withLock {
                        $0.lastConfidence = effectiveConfidence
                        $0.consecutiveMissCount = 0
                        if abs(primaryRes.deltaY) < 12 && $0.rollbackStreak == 0 {
                            $0.rollbackStreak = 1
                            $0.isPaused = false
                            return makeProgress(state: $0, status: .recovering(confidence: effectiveConfidence, missCount: 1), confidence: effectiveConfidence)
                        }
                        $0.rollbackStreak += 1
                        $0.isPaused = true
                        return makeProgress(state: $0, status: .rolledBack(deltaY: primaryRes.deltaY), confidence: effectiveConfidence)
                    }
                }
                if abs(primaryRes.deltaY) <= 2 {
                    return stateLock.withLock {
                        $0.lastConfidence = effectiveConfidence
                        $0.consecutiveMissCount = 0
                        $0.rollbackStreak = 0
                        $0.isPaused = false
                        return makeProgress(state: $0, status: .stationary, confidence: effectiveConfidence)
                    }
                }
                if config.minCommitStridePixels > 0, !snapshot.isProv, abs(primaryRes.deltaY) < config.minCommitStridePixels {
                    let shouldHoldSubStride: Bool = stateLock.withLock { state in
                        if let prevSub = state.pendingSubStrideDeltaY, abs(primaryRes.deltaY - prevSub) <= 1 {
                            state.subStrideStillCount += 1
                        } else {
                            state.pendingSubStrideDeltaY = primaryRes.deltaY
                            state.subStrideStillCount = 0
                        }
                        if state.subStrideStillCount < 3 {
                            state.consecutiveMissCount = 0
                            state.rollbackStreak = 0
                            state.isPaused = false
                            return true
                        }
                        state.pendingSubStrideDeltaY = nil
                        state.subStrideStillCount = 0
                        return false
                    }
                    if shouldHoldSubStride {
                        return stateLock.withLock { makeProgress(state: $0, status: .stationary, confidence: effectiveConfidence) }
                    }
                } else if config.minCommitStridePixels > 0 {
                    stateLock.withLock {
                        $0.pendingSubStrideDeltaY = nil
                        $0.subStrideStillCount = 0
                    }
                }

                if snapshot.staging.stripCount == 1, !snapshot.isProv {
                    if !primaryRes.residualsReadyForDeltaY {
                        computeAlignedRowMADs(
                            prevSamples: activeAnchor.fullResSamples,
                            curSamples: scratch.curFullResSamples,
                            safeTop: candidateTop,
                            safeBottom: candidateBottom,
                            deltaY: primaryRes.deltaY,
                            out: &scratch.alignedResiduals
                        )
                    }
                    let (candTop, candBot) = detectCandidateTranslucentEdgeBands(
                        alignedResiduals: scratch.alignedResiduals,
                        safeTop: candidateTop,
                        safeBottom: candidateBottom,
                        height: height
                    )
                    if candTop > candidateTop || candBot < candidateBottom {
                        let snapAnchor = activeAnchor
                        stateLock.withLock {
                            $0.provisionalSnapshot = ProvisionalRollbackSnapshot(
                                viewportY: $0.viewportY, capturedMinY: $0.capturedMinY, capturedMaxY: $0.capturedMaxY,
                                currentAnchor: snapAnchor, recentAnchors: $0.recentAnchors, safeTop: $0.safeTop, safeBottom: $0.safeBottom,
                                persistentSafeTop: $0.persistentSafeTop, persistentSafeBottom: $0.persistentSafeBottom,
                                pendingHeaderRGBA: $0.pendingHeaderRGBA, pendingHeaderHeight: $0.pendingHeaderHeight,
                                pendingFooterRGBA: $0.pendingFooterRGBA, pendingFooterHeight: $0.pendingFooterHeight
                            )
                            $0.isProvisional = true
                            $0.provisionalSafeTop = candTop
                            $0.provisionalSafeBottom = candBot
                        }
                        return try applyMatchedDisplacement(
                            deltaY: primaryRes.deltaY, confidence: effectiveConfidence, reuseAlignedResiduals: false,
                            activeAnchor: activeAnchor, recentAnchors: snapshot.recent, capturedMinY: activeMinY, capturedMaxY: activeMaxY,
                            curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA, geom: geom,
                            candidateTop: candTop, candidateBottom: candBot, opaqueTop: candTop, opaqueBottom: candBot,
                            snapshot: (candTop, candBot, 0, 0, 0, 0), staging: snapshot.staging, provisionalMode: true, hadBackpressureDrop: hadBackpressureDrop
                        )
                    }
                }

                return try applyMatchedDisplacement(
                    deltaY: primaryRes.deltaY, confidence: effectiveConfidence, reuseAlignedResiduals: primaryRes.residualsReadyForDeltaY,
                    activeAnchor: activeAnchor, recentAnchors: snapshot.recent, capturedMinY: activeMinY, capturedMaxY: activeMaxY,
                    curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA, geom: geom,
                    candidateTop: candidateTop, candidateBottom: candidateBottom, opaqueTop: opaqueTop, opaqueBottom: opaqueBottom,
                    snapshot: (effectivePersistentTop, effectivePersistentBottom, snapshot.tStreak, snapshot.bStreak, snapshot.oTopStreak, snapshot.oBotStreak),
                    staging: snapshot.staging, provisionalMode: false, hadBackpressureDrop: hadBackpressureDrop
                )
            }

            // 8. Provisional Safe Band (first-frame large scroll with fixed bar) -> RAM delayed commit
            if snapshot.staging.stripCount == 1, !snapshot.isProv {
                let insetTop = max(candidateTop, Int(Double(height) * 0.15)), insetBottom = min(candidateBottom, Int(Double(height) * 0.85))
                if insetBottom - insetTop >= 48 {
                    let provRes = registerAgainstAnchor(anchor: activeAnchor, geom: geom, safeTop: insetTop, safeBottom: insetBottom)
                    let provMaxStep = Int(Double(insetBottom - insetTop) * 0.78)
                    let provBackpressureGate = !hadBackpressureDrop
                        || Self.passesBackpressureDropGate(provRes, safeHeight: insetBottom - insetTop)
                    if !provRes.isAmbiguousPeriodic, provRes.confidence >= 0.86, provRes.p60AlignedMAD <= 5.0,
                       abs(provRes.deltaY) > 2, abs(provRes.deltaY) <= provMaxStep, (config.allowBidirectional || provRes.deltaY > 0), provBackpressureGate {
                        computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: 0, safeBottom: height, deltaY: provRes.deltaY, out: &scratch.alignedResiduals)
                        let (inferredTop, inferredBottom) = inferProvisionalSafeBand(alignedResiduals: scratch.alignedResiduals, height: height, fallbackTop: insetTop, fallbackBottom: insetBottom)
                        let snapAnchor = activeAnchor
                        stateLock.withLock {
                            $0.provisionalSnapshot = ProvisionalRollbackSnapshot(
                                viewportY: $0.viewportY, capturedMinY: $0.capturedMinY, capturedMaxY: $0.capturedMaxY,
                                currentAnchor: snapAnchor, recentAnchors: $0.recentAnchors, safeTop: $0.safeTop, safeBottom: $0.safeBottom,
                                persistentSafeTop: $0.persistentSafeTop, persistentSafeBottom: $0.persistentSafeBottom,
                                pendingHeaderRGBA: $0.pendingHeaderRGBA, pendingHeaderHeight: $0.pendingHeaderHeight,
                                pendingFooterRGBA: $0.pendingFooterRGBA, pendingFooterHeight: $0.pendingFooterHeight
                            )
                            $0.isProvisional = true
                            $0.provisionalSafeTop = inferredTop
                            $0.provisionalSafeBottom = inferredBottom
                        }
                        return try applyMatchedDisplacement(
                            deltaY: provRes.deltaY, confidence: provRes.confidence, reuseAlignedResiduals: false,
                            activeAnchor: activeAnchor, recentAnchors: snapshot.recent, capturedMinY: activeMinY, capturedMaxY: activeMaxY,
                            curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA, geom: geom, candidateTop: inferredTop, candidateBottom: inferredBottom,
                            opaqueTop: inferredTop, opaqueBottom: inferredBottom,
                            snapshot: (inferredTop, inferredBottom, 0, 0, 0, 0), staging: snapshot.staging, provisionalMode: true, hadBackpressureDrop: hadBackpressureDrop
                        )
                    }
                }
            }

            // 9. Multi-anchor recovery + grace window
            return try handleRegistrationMiss(
                primaryRes: primaryRes, activeAnchor: activeAnchor, recentAnchors: snapshot.recent,
                curPtr: ptr, curBPR: bytesPerRow, curIsBGRA: isBGRA, geom: geom,
                safeTop: candidateTop, safeBottom: candidateBottom, staging: snapshot.staging, hadBackpressureDrop: hadBackpressureDrop
            )
        }
    }
}
