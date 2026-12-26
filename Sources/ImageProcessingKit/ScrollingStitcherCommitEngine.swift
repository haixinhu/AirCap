import CoreFoundationKit
import Foundation

extension ScrollingStitcher {
    // MARK: - Displacement Commit, Safe-Band Relaxation & Multi-Anchor Recovery

    nonisolated func applyMatchedDisplacement(
        deltaY rawDeltaY: Int, confidence: Double, reuseAlignedResiduals: Bool,
        activeAnchor: AnchorFrame, recentAnchors: [AnchorFrame], capturedMinY: Int, capturedMaxY: Int,
        curPtr: UnsafeRawPointer, curBPR: Int, curIsBGRA: Bool, geom: FrameGeometry,
        candidateTop: Int, candidateBottom: Int, opaqueTop: Int, opaqueBottom: Int,
        snapshot: (persistentTop: Int, persistentBottom: Int, topStreak: Int, bottomStreak: Int, opaqueTopStreak: Int, opaqueBottomStreak: Int),
        staging: StripDiskStagingBuffer, provisionalMode: Bool, hadBackpressureDrop: Bool
    ) throws -> ScrollingStitchProgress {
        // Verify newly proposed opaque edge trims don't actually scroll WITH rawDeltaY (e.g. uniform scrolling banner)
        var verifiedTop = candidateTop
        var verifiedBottom = candidateBottom
        var verifiedOpaqueTop = opaqueTop
        var verifiedOpaqueBottom = opaqueBottom
        if !provisionalMode, opaqueTop > snapshot.persistentTop, opaqueTop - abs(rawDeltaY) >= 8 {
            computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: 0, safeBottom: opaqueTop, deltaY: rawDeltaY, out: &scratch.alignedResiduals)
            if !scratch.alignedResiduals.isEmpty && percentileMADs(scratch.alignedResiduals).p60 <= 2.5 {
                verifiedOpaqueTop = snapshot.persistentTop
                verifiedTop = snapshot.persistentTop
            }
        }
        if !provisionalMode, opaqueBottom < snapshot.persistentBottom, (geom.height - opaqueBottom) - abs(rawDeltaY) >= 8 {
            computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: opaqueBottom, safeBottom: geom.height, deltaY: rawDeltaY, out: &scratch.alignedResiduals)
            if !scratch.alignedResiduals.isEmpty && percentileMADs(scratch.alignedResiduals).p60 <= 2.5 {
                verifiedOpaqueBottom = snapshot.persistentBottom
                verifiedBottom = snapshot.persistentBottom
            }
        }

        if !reuseAlignedResiduals || verifiedTop != candidateTop || verifiedBottom != candidateBottom {
            computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: verifiedTop, safeBottom: verifiedBottom, deltaY: rawDeltaY, out: &scratch.alignedResiduals)
        }
        let (refinedTop, refinedBottom, nextTopStreak, nextBottomStreak) = provisionalMode
            ? (verifiedTop, verifiedBottom, 0, 0)
            : updateTranslucentPersistenceGate(alignedResiduals: scratch.alignedResiduals, safeTop: verifiedTop, safeBottom: verifiedBottom, height: geom.height, prevPersistentTop: snapshot.persistentTop, prevPersistentBottom: snapshot.persistentBottom, topStreak: snapshot.topStreak, bottomStreak: snapshot.bottomStreak)
        let nextOpaqueTopStreak = (verifiedOpaqueTop > snapshot.persistentTop || (verifiedOpaqueTop >= 6 && verifiedOpaqueTop == snapshot.persistentTop)) ? snapshot.opaqueTopStreak + 1 : 0
        let nextOpaqueBottomStreak = (verifiedOpaqueBottom < snapshot.persistentBottom || (geom.height - verifiedOpaqueBottom >= 6 && verifiedOpaqueBottom == snapshot.persistentBottom)) ? snapshot.opaqueBottomStreak + 1 : 0

        // Active safe-band relaxation if a previously locked edge band is now scrolling with rawDeltaY
        var relaxTop = false
        var relaxBottom = false
        if !provisionalMode && abs(rawDeltaY) > 4 {
            if snapshot.persistentTop > 0 {
                var changed = 0, total = 0
                let step = max(1, snapshot.persistentTop / 16)
                var y = 0
                while y < snapshot.persistentTop {
                    if rowP85Diff(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, y: y) > 4 { changed += 1 }
                    total += 1
                    y += step
                }
                if total > 0 && Double(changed) / Double(total) >= 0.6 {
                    computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: 0, safeBottom: snapshot.persistentTop, deltaY: rawDeltaY, out: &scratch.alignedResiduals)
                    if !scratch.alignedResiduals.isEmpty && percentileMADs(scratch.alignedResiduals).p60 <= 2.5 { relaxTop = true }
                }
            }
            if snapshot.persistentBottom < geom.height {
                var changed = 0, total = 0
                let span = geom.height - snapshot.persistentBottom
                let step = max(1, span / 16)
                var y = snapshot.persistentBottom
                while y < geom.height {
                    if rowP85Diff(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, y: y) > 4 { changed += 1 }
                    total += 1
                    y += step
                }
                if total > 0 && Double(changed) / Double(total) >= 0.6 {
                    computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: snapshot.persistentBottom, safeBottom: geom.height, deltaY: rawDeltaY, out: &scratch.alignedResiduals)
                    if !scratch.alignedResiduals.isEmpty && percentileMADs(scratch.alignedResiduals).p60 <= 2.5 { relaxBottom = true }
                }
            }
        }
        let finalRelaxTop = relaxTop
        let finalRelaxBottom = relaxBottom

        // Odometry + Loop Closure snap against recentAnchors when revisiting captured territory
        var viewportY = activeAnchor.originY + rawDeltaY
        let safeH = refinedBottom - refinedTop
        if viewportY + refinedBottom <= capturedMaxY, viewportY + refinedTop >= capturedMinY, recentAnchors.count > 1, safeH >= 32 {
            let searchRadius = Int(Double(safeH) * 0.65)
            for hist in recentAnchors.reversed() where hist.originY != activeAnchor.originY && abs(viewportY - hist.originY) <= searchRadius {
                let loopRes = registerAgainstAnchor(anchor: hist, geom: geom, safeTop: refinedTop, safeBottom: refinedBottom)
                let candidateY = hist.originY + loopRes.deltaY
                let loopBackpressureGate = !hadBackpressureDrop
                    || Self.passesBackpressureDropGate(loopRes, safeHeight: safeH)
                if !loopRes.isAmbiguousPeriodic, loopRes.confidence >= 0.94, loopRes.p60AlignedMAD <= 2.5, abs(candidateY - viewportY) <= 16, loopBackpressureGate {
                    viewportY = candidateY
                    stateLock.withLock { $0.telemetry.loopClosureSnaps += 1 }
                    break
                }
            }
        }

        let resolvedViewportY = viewportY
        let width = geom.width, height = geom.height
        let (prevHeaderH, prevFooterH) = stateLock.withLock { ($0.pendingHeaderHeight, $0.pendingFooterHeight) }
        let newHeaderHeight = max(0, refinedTop), newFooterHeight = max(0, height - refinedBottom)
        let plannedFooterTrim = (newFooterHeight > prevFooterH && (newFooterHeight - prevFooterH) < (staging.lastStripHeight ?? 0)) ? (newFooterHeight - prevFooterH) : 0
        let plannedHeaderTrim = (newHeaderHeight > prevHeaderH && (newHeaderHeight - prevHeaderH) < (staging.firstStripHeight ?? 0)) ? (newHeaderHeight - prevHeaderH) : 0

        let tailExtension = min(safeH, max(0, (resolvedViewportY + refinedBottom) - (capturedMaxY - plannedFooterTrim)))
        let headExtension = config.allowBidirectional ? min(safeH, max(0, (capturedMinY + plannedHeaderTrim) - (resolvedViewportY + refinedTop))) : 0
        let newAnchor = AnchorFrame(originY: resolvedViewportY, fullResSamples: scratch.curFullResSamples, ds2Luma: scratch.curDS2Luma, probeGrid: scratch.curProbeGrid, col4Energies: scratch.curCol4Energies)

        // Case A / Case B: Extension at Tail (down) or Head (up)
        if tailExtension > 2 || headExtension > 2 {
            let isHead = tailExtension <= 2
            let extensionRows = isHead ? headExtension : tailExtension
            let edgeBandH = isHead ? newHeaderHeight : newFooterHeight
            let edgeBandData: Data? = edgeBandH > 0 ? try extractRGBASlice(from: curPtr, isBGRA: curIsBGRA, width: width, startRow: isHead ? 0 : refinedBottom, rowCount: edgeBandH, bytesPerRow: curBPR) : nil
            let featherRows = min(config.seamFeatherRows, max(0, extensionRows / 2))
            let overlapStart = isHead ? (refinedTop + extensionRows) : (refinedBottom - extensionRows - featherRows)
            let overlapValid = featherRows > 0 && (isHead ? overlapStart + featherRows <= refinedBottom : overlapStart >= refinedTop)
            let overlapSlice: Data? = overlapValid ? try extractRGBASlice(from: curPtr, isBGRA: curIsBGRA, width: width, startRow: overlapStart, rowCount: featherRows, bytesPerRow: curBPR) : nil

            let otherEdgeH = isHead ? prevFooterH : prevHeaderH
            let plannedTrim = isHead ? plannedHeaderTrim : plannedFooterTrim
            let clampedRows = min(extensionRows, max(0, config.maxOutputHeightPixels - otherEdgeH - (staging.totalHeight - plannedTrim) - edgeBandH))
            guard clampedRows > 0 else {
                return stateLock.withLock { makeProgress(state: $0, status: .heightLimitReached(totalHeight: $0.pendingHeaderHeight + staging.totalHeight + $0.pendingFooterHeight), confidence: confidence) }
            }
            let sliceStart = isHead ? (refinedTop + extensionRows - clampedRows) : (refinedBottom - extensionRows)
            let finalStripData = try extractRGBASlice(from: curPtr, isBGRA: curIsBGRA, width: width, startRow: sliceStart, rowCount: clampedRows, bytesPerRow: curBPR)

            if provisionalMode {
                try staging.stageProvisionalStrip(
                    isHead: isHead,
                    rgbaPixels: finalStripData,
                    height: clampedRows,
                    overlapRows: overlapSlice,
                    featherRows: featherRows,
                    pendingTrimCount: plannedTrim
                )
                return stateLock.withLock { state in
                    if isHead {
                        state.capturedMinY += plannedTrim - clampedRows
                        if edgeBandH > 0 {
                            state.pendingHeaderRGBA = edgeBandData
                            state.pendingHeaderHeight = edgeBandH
                        }
                    } else {
                        state.capturedMaxY += clampedRows - plannedTrim
                        if edgeBandH > 0 {
                            state.pendingFooterRGBA = edgeBandData
                            state.pendingFooterHeight = edgeBandH
                        }
                    }
                    finalizeStateUpdate(&state, viewportY: resolvedViewportY, newAnchor: newAnchor, refinedTop: refinedTop, refinedBottom: refinedBottom, topStreak: nextTopStreak, bottomStreak: nextBottomStreak, opaqueTopStreak: nextOpaqueTopStreak, opaqueBottomStreak: nextOpaqueBottomStreak, relaxTop: finalRelaxTop, relaxBottom: finalRelaxBottom, frameHeight: height, rawDeltaY: rawDeltaY, confidence: confidence, commitBand: false)
                    let totalH = state.pendingHeaderHeight + staging.totalHeight + state.pendingFooterHeight
                    return makeProgress(state: state, status: isHead ? .prepended(deltaY: clampedRows, confidence: confidence, totalHeight: totalH) : .appended(deltaY: clampedRows, confidence: confidence, totalHeight: totalH), confidence: confidence)
                }
            }

            return try stateLock.withLock { state in
                if isHead {
                    if plannedTrim > 0 {
                        _ = try staging.trimTopRows(plannedTrim)
                        state.capturedMinY += plannedTrim
                    }
                    if let overlapSlice { _ = try staging.blendHeadRows(with: overlapSlice, rowCount: featherRows) }
                    try staging.prependStrip(rgbaPixels: finalStripData, height: clampedRows)
                    state.capturedMinY -= clampedRows
                    if edgeBandH > 0 {
                        state.pendingHeaderRGBA = edgeBandData
                        state.pendingHeaderHeight = edgeBandH
                    }
                } else {
                    let prevPendingData = state.pendingFooterRGBA
                    let origCapturedMaxY = state.capturedMaxY
                    var trimmedData: Data?, trimmedCount = 0
                    if plannedTrim > 0 {
                        trimmedData = try staging.trimBottomRows(plannedTrim)
                        trimmedCount = plannedTrim
                        state.capturedMaxY -= plannedTrim
                    }
                    var originalTail: Data?, blendedCount = 0
                    if let overlapSlice {
                        originalTail = try staging.blendTailRows(with: overlapSlice, rowCount: featherRows)
                        if originalTail != nil {
                            blendedCount = featherRows
                        }
                    }
                    let checkpoint = UndoCheckpoint(
                        prevAnchor: activeAnchor, prevViewportY: state.viewportY, prevCapturedMinY: state.capturedMinY, prevCapturedMaxY: origCapturedMaxY,
                        prevSafeTop: state.safeTop, prevSafeBottom: state.safeBottom, prevPersistentTop: state.persistentSafeTop, prevPersistentBottom: state.persistentSafeBottom,
                        prevTopStreak: state.topResidualStreak, prevBottomStreak: state.bottomResidualStreak,
                        prevPendingHeaderRGBA: state.pendingHeaderRGBA, prevPendingHeaderHeight: state.pendingHeaderHeight,
                        prevPendingFooterRGBA: prevPendingData, prevPendingFooterHeight: prevFooterH,
                        trimmedFooterRows: trimmedData, trimmedFooterCount: trimmedCount, originalTailRows: originalTail, blendedTailCount: blendedCount
                    )
                    try staging.appendStrip(rgbaPixels: finalStripData, height: clampedRows)
                    state.undoStack.append(checkpoint)
                    if state.undoStack.count > Self.maxUndoCheckpoints { state.undoStack.removeFirst(state.undoStack.count - Self.maxUndoCheckpoints) }
                    state.capturedMaxY += clampedRows
                    state.pendingFooterRGBA = edgeBandData
                    state.pendingFooterHeight = edgeBandH
                }
                finalizeStateUpdate(&state, viewportY: resolvedViewportY, newAnchor: newAnchor, refinedTop: refinedTop, refinedBottom: refinedBottom, topStreak: nextTopStreak, bottomStreak: nextBottomStreak, opaqueTopStreak: nextOpaqueTopStreak, opaqueBottomStreak: nextOpaqueBottomStreak, relaxTop: finalRelaxTop, relaxBottom: finalRelaxBottom, frameHeight: height, rawDeltaY: rawDeltaY, confidence: confidence, commitBand: true)
                let reportedH = state.pendingHeaderHeight + staging.totalHeight + state.pendingFooterHeight
                return makeProgress(state: state, status: isHead ? .prepended(deltaY: clampedRows, confidence: confidence, totalHeight: reportedH) : .appended(deltaY: clampedRows, confidence: confidence, totalHeight: reportedH), confidence: confidence)
            }
        }

        // Case C: Inside already-captured [capturedMinY, capturedMaxY)
        return stateLock.withLock { state in
            finalizeStateUpdate(&state, viewportY: resolvedViewportY, newAnchor: newAnchor, refinedTop: refinedTop, refinedBottom: refinedBottom, topStreak: nextTopStreak, bottomStreak: nextBottomStreak, opaqueTopStreak: nextOpaqueTopStreak, opaqueBottomStreak: nextOpaqueBottomStreak, relaxTop: finalRelaxTop, relaxBottom: finalRelaxBottom, frameHeight: height, rawDeltaY: rawDeltaY, confidence: confidence, commitBand: false)
            return makeProgress(state: state, status: .inCapturedRange(viewportY: resolvedViewportY, confidence: confidence), confidence: confidence)
        }
    }

    nonisolated func finalizeStateUpdate(
        _ state: inout SessionState, viewportY: Int, newAnchor: AnchorFrame,
        refinedTop: Int, refinedBottom: Int, topStreak: Int, bottomStreak: Int,
        opaqueTopStreak: Int, opaqueBottomStreak: Int, relaxTop: Bool, relaxBottom: Bool, frameHeight: Int,
        rawDeltaY: Int, confidence: Double, commitBand: Bool
    ) {
        state.viewportY = viewportY
        state.currentAnchor = newAnchor
        appendRecentAnchor(&state.recentAnchors, anchor: newAnchor)
        if commitBand {
            state.safeTop = refinedTop
            state.safeBottom = refinedBottom
            state.topResidualStreak = topStreak
            state.bottomResidualStreak = bottomStreak
            state.opaqueTopStreak = opaqueTopStreak
            state.opaqueBottomStreak = opaqueBottomStreak
            if opaqueTopStreak >= 2 || topStreak >= 2 { state.persistentSafeTop = refinedTop }
            if opaqueBottomStreak >= 2 || bottomStreak >= 2 { state.persistentSafeBottom = refinedBottom }
            if relaxTop {
                state.relaxTopStreak += 1
                if state.relaxTopStreak >= 2 {
                    state.persistentSafeTop = 0
                    state.safeTop = 0
                    state.relaxTopStreak = 0
                }
            } else {
                state.relaxTopStreak = 0
            }
            if relaxBottom {
                state.relaxBottomStreak += 1
                if state.relaxBottomStreak >= 2 {
                    state.persistentSafeBottom = frameHeight
                    state.safeBottom = frameHeight
                    state.relaxBottomStreak = 0
                }
            } else {
                state.relaxBottomStreak = 0
            }
        }
        state.lastConfidence = confidence
        state.isPaused = false
        state.consecutiveMissCount = 0
        state.rollbackStreak = 0
        state.prevDeltaY2 = state.prevDeltaY1
        state.prevDeltaY1 = rawDeltaY
    }

    nonisolated func appendRecentAnchor(_ list: inout [AnchorFrame], anchor: AnchorFrame) {
        if let idx = list.firstIndex(where: { abs($0.originY - anchor.originY) < 40 }) { list[idx] = anchor }
        else { list.append(anchor) }
        if list.count > Self.maxRecentAnchors {
            let minIdx = list.enumerated().min(by: { $0.element.originY < $1.element.originY })?.offset ?? 0
            let maxIdx = list.enumerated().max(by: { $0.element.originY < $1.element.originY })?.offset ?? 0
            let removeIdx = (0..<list.count).first { $0 != minIdx && $0 != maxIdx } ?? 0
            list.remove(at: removeIdx)
        }
    }

    nonisolated func inferProvisionalSafeBand(alignedResiduals: [(curRow: Int, mad: Double, p75: Double)], height: Int, fallbackTop: Int, fallbackBottom: Int) -> (top: Int, bottom: Int) {
        guard !alignedResiduals.isEmpty else { return (fallbackTop, fallbackBottom) }
        let maxMargin = Int(Double(height) * 0.35)
        var topBand = 0
        for (idx, entry) in alignedResiduals.prefix(maxMargin).enumerated() { if entry.mad > 3.0 { topBand = idx + 1 } else if topBand > 0 { break } }
        var bottomBand = 0
        for (idx, entry) in alignedResiduals.suffix(maxMargin).reversed().enumerated() { if entry.mad > 3.0 { bottomBand = idx + 1 } else if bottomBand > 0 { break } }
        let outTop = topBand >= 6 ? topBand : 0
        let outBottom = bottomBand >= 6 ? (height - bottomBand) : height
        return (outBottom - outTop >= 48) ? (outTop, outBottom) : (fallbackTop, fallbackBottom)
    }

    nonisolated func handleRegistrationMiss(
        primaryRes: RegistrationResult, activeAnchor: AnchorFrame, recentAnchors: [AnchorFrame],
        curPtr: UnsafeRawPointer, curBPR: Int, curIsBGRA: Bool, geom: FrameGeometry,
        safeTop: Int, safeBottom: Int, staging: StripDiskStagingBuffer, hadBackpressureDrop: Bool
    ) throws -> ScrollingStitchProgress {
        let safeHeight = safeBottom - safeTop, maxAllowedStep = Int(Double(safeHeight) * 0.86)
        let recoveryThreshold = max(config.minConfidence + 0.04, 0.80)
        let (minY, maxY, snap) = stateLock.withLock { ($0.capturedMinY, $0.capturedMaxY, ($0.persistentSafeTop, $0.persistentSafeBottom, $0.topResidualStreak, $0.bottomResidualStreak, $0.opaqueTopStreak, $0.opaqueBottomStreak)) }

        for oldAnchor in recentAnchors.reversed() where oldAnchor.originY != activeAnchor.originY {
            guard abs(oldAnchor.originY - activeAnchor.originY) <= maxAllowedStep * 2 else { continue }
            let res = registerAgainstAnchor(anchor: oldAnchor, geom: geom, safeTop: safeTop, safeBottom: safeBottom)
            guard !res.isAmbiguousPeriodic, res.confidence >= recoveryThreshold, res.p60AlignedMAD <= config.maxAlignedPixelMAD else { continue }
            if hadBackpressureDrop, !Self.passesBackpressureDropGate(res, safeHeight: safeHeight) { continue }
            let effectiveDelta = (oldAnchor.originY + res.deltaY) - activeAnchor.originY
            if abs(effectiveDelta) <= 2 {
                return stateLock.withLock {
                    $0.lastConfidence = res.confidence
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak = 0
                    $0.isPaused = false
                    return makeProgress(state: $0, status: .stationary, confidence: res.confidence)
                }
            }
            if !config.allowBidirectional && effectiveDelta < -2 {
                return stateLock.withLock {
                    $0.lastConfidence = res.confidence
                    $0.consecutiveMissCount = 0
                    $0.rollbackStreak += 1
                    $0.isPaused = true
                    return makeProgress(state: $0, status: .rolledBack(deltaY: effectiveDelta), confidence: res.confidence)
                }
            }
            if abs(effectiveDelta) <= maxAllowedStep {
                if safeHeight - abs(effectiveDelta) >= 16 {
                    computeAlignedRowMADs(prevSamples: activeAnchor.fullResSamples, curSamples: scratch.curFullResSamples, safeTop: safeTop, safeBottom: safeBottom, deltaY: effectiveDelta, out: &scratch.alignedResiduals)
                    guard percentileMADs(scratch.alignedResiduals).p60 <= config.maxAlignedPixelMAD + 4.0 else { continue }
                }
                return try applyMatchedDisplacement(
                    deltaY: effectiveDelta, confidence: res.confidence, reuseAlignedResiduals: false,
                    activeAnchor: activeAnchor, recentAnchors: recentAnchors, capturedMinY: minY, capturedMaxY: maxY,
                    curPtr: curPtr, curBPR: curBPR, curIsBGRA: curIsBGRA, geom: geom, candidateTop: safeTop, candidateBottom: safeBottom,
                    opaqueTop: safeTop, opaqueBottom: safeBottom,
                    snapshot: snap, staging: staging, provisionalMode: false, hadBackpressureDrop: hadBackpressureDrop
                )
            }
        }

        return stateLock.withLock { state in
            state.consecutiveMissCount += 1
            if state.consecutiveMissCount <= config.recoveryGraceFrames {
                return makeProgress(state: state, status: .recovering(confidence: primaryRes.confidence, missCount: state.consecutiveMissCount), confidence: state.lastConfidence)
            }
            state.lastConfidence = primaryRes.confidence
            state.isPaused = true
            return makeProgress(state: state, status: .tooFast(confidence: primaryRes.confidence), confidence: primaryRes.confidence)
        }
    }
}
