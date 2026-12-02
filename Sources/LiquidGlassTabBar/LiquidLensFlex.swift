import Foundation
import CoreGraphics
import QuartzCore

/// Ported from Telegram-iOS (`LiquidLens/Sources/LiquidLensFlex.swift`),
/// reproducing UIKit's `_UIFlexInteraction` squash, stretch, and drift physics for moving lenses.
public struct LiquidLensFlex: Equatable, Sendable {
    public var scaleX: CGFloat
    public var scaleY: CGFloat
    public var driftX: CGFloat
    public var driftY: CGFloat

    public init(scaleX: CGFloat, scaleY: CGFloat, driftX: CGFloat, driftY: CGFloat) {
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.driftX = driftX
        self.driftY = driftY
    }

    public static let identity = LiquidLensFlex(scaleX: 1.0, scaleY: 1.0, driftX: 0.0, driftY: 0.0)

    public var transform: CATransform3D {
        CATransform3DTranslate(CATransform3DMakeScale(self.scaleX, self.scaleY, 1.0), self.driftX, self.driftY, 0.0)
    }

    public static func target(size: CGSize, velocity: CGPoint, acceleration: CGPoint) -> LiquidLensFlex {
        let spec = LiquidLensFlexSpec(size: size)
        let rangeX = spec.scaleRange(dimension: size.width)
        let rangeY = spec.scaleRange(dimension: size.height)
        let normalizedX = acceleration.x / spec.movementNormalizationFactor
        let normalizedY = acceleration.y / spec.movementNormalizationFactor

        var result = LiquidLensFlex.identity
        if normalizedX != 0.0 && !normalizedX.isNaN {
            let stretch = softClamp(lerp(normalizedX, 1.0, rangeX.max), rangeX.min, rangeX.max)
            result.scaleX += stretch - 1.0
            result.driftX += (1.0 - stretch) * 0.5 * size.width * direction(velocity.x)
            result.scaleY += softClamp(lerp(normalizedX, 1.0, rangeY.min), rangeY.min, rangeY.max) - 1.0
        }
        if normalizedY != 0.0 && !normalizedY.isNaN {
            let stretch = softClamp(lerp(normalizedY, 1.0, rangeY.max), rangeY.min, rangeY.max)
            result.scaleY += stretch - 1.0
            result.driftY += (1.0 - stretch) * 0.5 * size.height * direction(velocity.y)
            result.scaleX += softClamp(lerp(normalizedY, 1.0, rangeX.min), rangeX.min, rangeX.max) - 1.0
        }
        return result
    }
}

public struct LiquidLensMotion: Equatable, Sendable {
    public private(set) var velocity: CGPoint = .zero
    public private(set) var acceleration: CGPoint = .zero

    private var position: CGPoint?
    private var timestamp: Double = 0.0
    private var hasVelocity: Bool = false
    private var hasAcceleration: Bool = false

    public init() {}

    public mutating func reset() {
        self = LiquidLensMotion()
    }

    public mutating func add(position sample: CGPoint, timestamp: Double) {
        guard let position = self.position else {
            self.position = sample
            self.timestamp = timestamp
            return
        }
        let deltaTime = timestamp - self.timestamp
        if deltaTime <= 0.0 {
            return
        }
        let weight = 1.0 - pow(0.7, deltaTime * 120.0)

        let filteredPosition = CGPoint(x: lerp(weight, position.x, sample.x), y: lerp(weight, position.y, sample.y))
        let sampleVelocity = CGPoint(x: (filteredPosition.x - position.x) / deltaTime, y: (filteredPosition.y - position.y) / deltaTime)
        let velocity = self.hasVelocity ? CGPoint(x: lerp(weight, self.velocity.x, sampleVelocity.x), y: lerp(weight, self.velocity.y, sampleVelocity.y)) : sampleVelocity
        let sampleAcceleration = CGPoint(x: (abs(velocity.x) - abs(self.velocity.x)) / deltaTime, y: (abs(velocity.y) - abs(self.velocity.y)) / deltaTime)
        let acceleration = self.hasAcceleration ? CGPoint(x: lerp(weight, self.acceleration.x, sampleAcceleration.x), y: lerp(weight, self.acceleration.y, sampleAcceleration.y)) : sampleAcceleration

        self.position = filteredPosition
        self.timestamp = timestamp
        self.velocity = velocity
        self.acceleration = acceleration
        self.hasVelocity = true
        self.hasAcceleration = true
    }
}

public struct LiquidLensFlexAnimator: Equatable, Sendable {
    public private(set) var flex: LiquidLensFlex = .identity
    private var velocity: LiquidLensFlex = LiquidLensFlex(scaleX: 0.0, scaleY: 0.0, driftX: 0.0, driftY: 0.0)

    public init() {}

    public var isSettled: Bool {
        let flex = self.flex
        let velocity = self.velocity
        return abs(flex.scaleX - 1.0) < 0.0005 && abs(flex.scaleY - 1.0) < 0.0005 &&
            abs(flex.driftX) < 0.01 && abs(flex.driftY) < 0.01 &&
            abs(velocity.scaleX) < 0.005 && abs(velocity.scaleY) < 0.005 &&
            abs(velocity.driftX) < 0.1 && abs(velocity.driftY) < 0.1
    }

    public mutating func reset() {
        self = LiquidLensFlexAnimator()
    }

    public mutating func step(toward target: LiquidLensFlex, size: CGSize, isTracking: Bool, deltaTime: Double) {
        let spec = LiquidLensFlexSpec(size: size)
        let response = isTracking ? spec.trackingResponse : spec.response
        let dampingRatio = isTracking ? spec.trackingDampingRatio : spec.dampingRatio
        let stiffness = pow(2.0 * CGFloat.pi / response, 2.0)
        let damping = 4.0 * CGFloat.pi * dampingRatio / response

        var remaining = CGFloat(max(0.0, min(deltaTime, 0.1)))
        while remaining > 0.0 {
            let step = min(remaining, 1.0 / 480.0)
            remaining -= step
            springStep(&self.flex.scaleX, &self.velocity.scaleX, target.scaleX, stiffness, damping, step)
            springStep(&self.flex.scaleY, &self.velocity.scaleY, target.scaleY, stiffness, damping, step)
            springStep(&self.flex.driftX, &self.velocity.driftX, target.driftX, stiffness, damping, step)
            springStep(&self.flex.driftY, &self.velocity.driftY, target.driftY, stiffness, damping, step)
        }
    }
}

struct LiquidLensFlexSpec {
    let movementScalePoints: CGFloat
    let movementMinScale: CGFloat
    let movementMaxScale: CGFloat
    let movementNormalizationFactor: CGFloat
    let response: CGFloat
    let dampingRatio: CGFloat
    let trackingResponse: CGFloat
    let trackingDampingRatio: CGFloat

    init(size: CGSize) {
        var fraction = (min(size.width, size.height) - 37.0) / (70.0 - 37.0)
        if !fraction.isFinite || fraction < 0.0 {
            fraction = 0.0
        }
        fraction = min(fraction, 1.0)

        self.movementScalePoints = lerp(fraction, 10.0, 100.0)
        self.movementMinScale = lerp(fraction, 0.9, 0.75)
        self.movementMaxScale = lerp(fraction, 1.1, 1.15)
        self.movementNormalizationFactor = lerp(fraction, 2000.0, 2500.0)
        self.response = lerp(fraction, 0.444, 0.5)
        self.dampingRatio = lerp(fraction, 0.56, 1.0)
        self.trackingResponse = lerp(fraction, 0.444, 0.5)
        self.trackingDampingRatio = lerp(fraction, 0.56, 0.9)
    }

    func scaleRange(dimension: CGFloat) -> (min: CGFloat, max: CGFloat) {
        if dimension <= 0.0 {
            return (1.0, 1.0)
        }
        return (
            max(self.movementMinScale, (dimension - self.movementScalePoints) / dimension),
            min((dimension + self.movementScalePoints) / dimension, self.movementMaxScale)
        )
    }
}

private func lerp(_ t: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
    (1.0 - t) * a + t * b
}

private func softClamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
    let reach = (upper - lower) / 3.0
    if reach <= 0.0 {
        return min(max(value, lower), upper)
    }
    if value < lower {
        return lower + reach * tanh(0.55 * (value - lower) / reach)
    } else if value > upper {
        return upper + reach * tanh(0.55 * (value - upper) / reach)
    } else {
        return value
    }
}

private func direction(_ value: CGFloat) -> CGFloat {
    if value > 0.0 { return 1.0 }
    if value < 0.0 { return -1.0 }
    return 0.0
}

private func springStep(_ value: inout CGFloat, _ velocity: inout CGFloat, _ target: CGFloat, _ stiffness: CGFloat, _ damping: CGFloat, _ deltaTime: CGFloat) {
    let force = -stiffness * (value - target) - damping * velocity
    velocity += force * deltaTime
    value += velocity * deltaTime
}
