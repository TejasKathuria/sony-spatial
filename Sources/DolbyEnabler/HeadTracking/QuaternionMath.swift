import Foundation
import AVFAudio

/// Unit quaternion representing 3D orientation in Apple's right-handed audio space:
/// +X = Right, +Y = Up, -Z = Forward (+Z = Backward).
public struct Quaternion: Sendable, Equatable {
    public var w: Double
    public var x: Double
    public var y: Double
    public var z: Double

    public static let identity = Quaternion(w: 1, x: 0, y: 0, z: 0)

    public init(w: Double, x: Double, y: Double, z: Double) {
        self.w = w
        self.x = x
        self.y = y
        self.z = z
    }

    /// Converts an Android Head Tracker axis-angle rotation vector (rx, ry, rz in radians,
    /// where +X = Right, +Y = Forward, +Z = Up) into Apple audio space (+X = Right, +Y = Up, -Z = Forward).
    public static func fromAndroidAxisAngle(rx: Double, ry: Double, rz: Double) -> Quaternion {
        // Map Android (X=Right, Y=Forward, Z=Up) -> Apple (X=Right, Y=Up, Z=-Forward)
        let ax = rx
        let ay = rz
        let az = -ry

        let angle = sqrt(ax * ax + ay * ay + az * az)
        if angle < 1e-8 {
            return .identity
        }
        let half = angle * 0.5
        let s = sin(half) / angle
        return Quaternion(w: cos(half), x: ax * s, y: ay * s, z: az * s).normalized
    }

    public var normalized: Quaternion {
        let len = sqrt(w * w + x * x + y * y + z * z)
        guard len > 1e-12 else { return .identity }
        let inv = 1.0 / len
        return Quaternion(w: w * inv, x: x * inv, y: y * inv, z: z * inv)
    }

    public var conjugate: Quaternion {
        Quaternion(w: w, x: -x, y: -y, z: -z)
    }

    public static func * (lhs: Quaternion, rhs: Quaternion) -> Quaternion {
        Quaternion(
            w: lhs.w * rhs.w - lhs.x * rhs.x - lhs.y * rhs.y - lhs.z * rhs.z,
            x: lhs.w * rhs.x + lhs.x * rhs.w + lhs.y * rhs.z - lhs.z * rhs.y,
            y: lhs.w * rhs.y - lhs.x * rhs.z + lhs.y * rhs.w + lhs.z * rhs.x,
            z: lhs.w * rhs.z + lhs.x * rhs.y - lhs.y * rhs.x + lhs.z * rhs.w
        )
    }

    /// Spherical linear interpolation for smooth head-tracking output.
    public static func slerp(_ a: Quaternion, _ b: Quaternion, t: Double) -> Quaternion {
        var bAdj = b
        var dot = a.w * b.w + a.x * b.x + a.y * b.y + a.z * b.z
        if dot < 0.0 {
            dot = -dot
            bAdj = Quaternion(w: -b.w, x: -b.x, y: -b.y, z: -b.z)
        }
        if dot > 0.9995 {
            return Quaternion(
                w: a.w + t * (bAdj.w - a.w),
                x: a.x + t * (bAdj.x - a.x),
                y: a.y + t * (bAdj.y - a.y),
                z: a.z + t * (bAdj.z - a.z)
            ).normalized
        }
        let theta0 = acos(min(max(dot, -1.0), 1.0))
        let theta = theta0 * t
        let sinTheta = sin(theta)
        let sinTheta0 = sin(theta0)
        let s0 = cos(theta) - dot * sinTheta / sinTheta0
        let s1 = sinTheta / sinTheta0
        return Quaternion(
            w: s0 * a.w + s1 * bAdj.w,
            x: s0 * a.x + s1 * bAdj.x,
            y: s0 * a.y + s1 * bAdj.y,
            z: s0 * a.z + s1 * bAdj.z
        ).normalized
    }

    /// Rotates a 3D vector by this unit quaternion.
    public func rotate(x vx: Double, y vy: Double, z vz: Double) -> (Double, Double, Double) {
        let qv = Quaternion(w: 0, x: vx, y: vy, z: vz)
        let res = self * qv * self.conjugate
        return (res.x, res.y, res.z)
    }

    /// Converts orientation to AVAudio3DVectorOrientation for AVAudioEnvironmentNode.
    public func toAVAudioVectorOrientation(yawScale: Double = 1.0, pitchScale: Double = 1.0) -> AVAudio3DVectorOrientation {
        if abs(yawScale - 1.0) < 1e-6 && abs(pitchScale - 1.0) < 1e-6 {
            let fwd = rotate(x: 0, y: 0, z: -1)
            let up = rotate(x: 0, y: 1, z: 0)
            return AVAudio3DVectorOrientation(
                forward: AVAudio3DVector(x: Float(fwd.0), y: Float(fwd.1), z: Float(fwd.2)),
                up: AVAudio3DVector(x: Float(up.0), y: Float(up.1), z: Float(up.2))
            )
        }
        let euler = toEulerDegrees()
        let yawRad = (euler.yaw * yawScale) * .pi / 180.0
        let pitchRad = (euler.pitch * pitchScale) * .pi / 180.0
        let rollRad = euler.roll * .pi / 180.0
        let scaled = Quaternion.fromEulerRadians(yaw: yawRad, pitch: pitchRad, roll: rollRad)
        let fwd = scaled.rotate(x: 0, y: 0, z: -1)
        let up = scaled.rotate(x: 0, y: 1, z: 0)
        return AVAudio3DVectorOrientation(
            forward: AVAudio3DVector(x: Float(fwd.0), y: Float(fwd.1), z: Float(fwd.2)),
            up: AVAudio3DVector(x: Float(up.0), y: Float(up.1), z: Float(up.2))
        )
    }

    /// Returns (yaw, pitch, roll) in degrees in Apple's audio coordinate frame.
    /// Yaw: +left / -right, Pitch: +up / -down, Roll: +tiltRight / -tiltLeft.
    public func toEulerDegrees() -> (yaw: Double, pitch: Double, roll: Double) {
        let sinPitch = 2.0 * (w * x - y * z)
        let pitch = asin(min(max(sinPitch, -1.0), 1.0))

        let sinYaw = 2.0 * (w * y + z * x)
        let cosYaw = 1.0 - 2.0 * (x * x + y * y)
        let yaw = atan2(sinYaw, cosYaw)

        let sinRoll = 2.0 * (w * z + x * y)
        let cosRoll = 1.0 - 2.0 * (z * z + x * x)
        let roll = atan2(sinRoll, cosRoll)

        let rad2deg = 180.0 / .pi
        return (yaw * rad2deg, pitch * rad2deg, roll * rad2deg)
    }

    public static func fromEulerRadians(yaw: Double, pitch: Double, roll: Double) -> Quaternion {
        let cy = cos(yaw * 0.5), sy = sin(yaw * 0.5)
        let cp = cos(pitch * 0.5), sp = sin(pitch * 0.5)
        let cr = cos(roll * 0.5), sr = sin(roll * 0.5)
        // Y (yaw) * X (pitch) * Z (roll)
        let qy = Quaternion(w: cy, x: 0, y: sy, z: 0)
        let qx = Quaternion(w: cp, x: sp, y: 0, z: 0)
        let qz = Quaternion(w: cr, x: 0, y: 0, z: sr)
        return (qy * qx * qz).normalized
    }
}
