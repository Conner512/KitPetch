import AppKit
import QuartzCore

/// Only the two foregrounds move. The glass, crop and hit targets stay put.
struct RecordingToolbarMotion {
    struct Sample {
        let outgoingAlpha, outgoingY, incomingAlpha, incomingY: CGFloat
    }

    let reduceMotion: Bool
    var duration: TimeInterval { reduceMotion ? 0.12 : 0.26 }

    func sample(at progress: Double) -> Sample {
        let t = CGFloat(min(1, max(0, progress)))
        func smooth(_ x: CGFloat) -> CGFloat {
            let p = min(1, max(0, x))
            return p * p * (3 - 2 * p)
        }
        if reduceMotion {
            let blend = smooth(t)
            return Sample(outgoingAlpha: 1 - blend, outgoingY: 0, incomingAlpha: blend, incomingY: 0)
        }
        // A short overlap avoids a blank toolbar without superimposing two
        // sets of labels at full opacity. Ease the incoming text into place.
        let exit = smooth(t / 0.51)
        let enter = smooth((t - 0.20) / 0.70)
        let remaining = 1 - t
        return Sample(outgoingAlpha: 1 - exit, outgoingY: 7 * exit,
                      incomingAlpha: enter, incomingY: -8 * remaining * remaining)
    }

    static let transitionKey = "recording.handoff"

    @MainActor func animate(from previous: NSView, to current: NSView) {
        guard let old = previous.layer, let new = current.layer else {
            previous.removeFromSuperview()
            return
        }
        let steps = 32
        let frames = (0...steps).map { sample(at: Double($0) / Double(steps)) }
        func sequence(_ path: String, _ values: KeyPath<Sample, CGFloat>) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: path)
            animation.values = frames.map { NSNumber(value: Double($0[keyPath: values])) }
            animation.duration = duration
            return animation
        }
        func group(_ alpha: KeyPath<Sample, CGFloat>, _ y: KeyPath<Sample, CGFloat>) -> CAAnimationGroup {
            let animation = CAAnimationGroup()
            animation.animations = [sequence("opacity", alpha)]
            if !reduceMotion { animation.animations?.append(sequence("transform.translation.y", y)) }
            animation.duration = duration
            return animation
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak previous] in
            Task { @MainActor in previous?.removeFromSuperview() }
        }
        previous.alphaValue = 0
        old.add(group(\.outgoingAlpha, \.outgoingY), forKey: Self.transitionKey)
        new.add(group(\.incomingAlpha, \.incomingY), forKey: Self.transitionKey)
        CATransaction.commit()
    }
}
