import Foundation
#if canImport(simd)
import simd
#endif

// MARK: Looks and options

/// How an STL model is lit and drawn.
package enum STLLook: Int, CaseIterable {
    /// Plain shading, no shadows: instant on any model.
    case fast
    /// Physically based material, image-based light, a soft shadow on the floor and
    /// ambient occlusion, so creases and holes read.
    case shaded
    /// Shaded, plus key, fill and rim lights, crisper shadows and extra anti-aliasing.
    case studio
    /// Ray traced (STLPathTracer): soft shadows, bounced light, reflections. Sharpens
    /// over a second or two each time the model stops moving.
    case photo

    package var title: String { ["Fast", "Shaded", "Studio", "Photo"][rawValue] }

    package init?(name: String) {
        guard let l = Self.allCases.first(where: { $0.title.lowercased() == name.lowercased() }) else { return nil }
        self = l
    }

    package static var saved: STLLook {
        get { STLLook(rawValue: UserDefaults.standard.integer(forKey: "STLLook")) ?? .fast }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "STLLook") }
    }
}

/// What the model looks made of.
package enum STLFinish: String, CaseIterable {
    case grey, clay, plastic, rubber, metal, anodised, glass, resin, colour

    package var title: String {
        switch self {
        case .grey: "Grey"
        case .clay: "Clay"
        case .plastic: "White plastic"
        case .rubber: "Rubber"
        case .metal: "Metal"
        case .anodised: "Anodised"
        case .glass: "Glass"
        case .resin: "Resin"
        case .colour: "Colour…"
        }
    }

    /// sRGB colour, roughness, metalness, kind. Anodised and Colour use the chosen colour.
    package func values(colour: SIMD3<Float>) -> (srgb: SIMD3<Float>, roughness: Float, metalness: Float, kind: STLMaterial.Kind) {
        switch self {
        case .grey: (SIMD3(0.62, 0.64, 0.68), 0.5, 0, .opaque)
        case .clay: (SIMD3(0.80, 0.73, 0.66), 0.9, 0, .opaque)
        case .plastic: (SIMD3(0.86, 0.86, 0.85), 0.3, 0, .opaque)
        case .rubber: (SIMD3(0.10, 0.10, 0.11), 0.85, 0, .opaque)
        case .metal: (SIMD3(0.86, 0.87, 0.89), 0.28, 1, .opaque)
        case .anodised: (colour, 0.22, 1, .opaque)
        case .glass: (SIMD3(0.90, 0.97, 0.95), 0.02, 0, .glass)
        case .resin: (SIMD3(0.98, 0.82, 0.55), 0.25, 0, .resin)
        case .colour: (colour, 0.4, 0, .opaque)
        }
    }

    package var usesColour: Bool { self == .colour || self == .anodised }
}

/// Where the camera looks from.
package enum STLView: String, CaseIterable {
    case threeQuarter = "iso", front, back, left, right, top

    package var title: String {
        switch self {
        case .threeQuarter: "Three-quarter"
        case .front: "Front"
        case .back: "Back"
        case .left: "Left"
        case .right: "Right"
        case .top: "Top"
        }
    }

    /// Direction from the model to the camera, in SceneKit's Y-up world (the model's
    /// front, -Y in the file, faces +Z here).
    package var direction: SIMD3<Float> {
        switch self {
        case .threeQuarter: simd_normalize(SIMD3(0.55, 0.45, 0.70))
        case .front: SIMD3(0, 0.0001, 1)
        case .back: SIMD3(0, 0.0001, -1)
        case .left: SIMD3(-1, 0.0001, 0)
        case .right: SIMD3(1, 0.0001, 0)
        case .top: SIMD3(0, 1, 0.0001)
        }
    }
}

/// Which way the section cut slices, through the middle of the model.
package enum STLSection: String, CaseIterable {
    case off, x, y, z

    package var title: String {
        switch self {
        case .off: "No cut"
        case .x: "Cut across X (width)"
        case .y: "Cut across Y (depth)"
        case .z: "Cut across Z (height)"
        }
    }

    /// The half taken away, as a world-space normal: the half facing the opening view.
    package var plane: SIMD3<Float> {
        switch self {
        case .off: .zero
        case .x: SIMD3(1, 0, 0)
        case .y: SIMD3(0, 0, 1)
        case .z: SIMD3(0, 1, 0)
        }
    }
}

// MARK: Lighting

/// The places the models can be lit in: real HDR panoramas from Poly Haven (CC0), bundled
/// in the app. See Resources/CREDITS.md.
package enum STLLighting: String, CaseIterable {
    /// A photo studio: white cyclorama, two octabox softboxes.
    case studio
    /// A loft with big windows: soft daylight from one side.
    case window
    /// An open overcast sky: shadowless and even, good for seeing shape.
    case overcast
    /// Low warm sun over water: long shadows, golden light.
    case sunset

    package var title: String {
        switch self {
        case .studio: "Studio"
        case .window: "Window"
        case .overcast: "Overcast"
        case .sunset: "Sunset"
        }
    }

    package var file: String {
        switch self {
        case .studio: "studio_small_09_1k"
        case .window: "photo_studio_loft_hall_1k"
        case .overcast: "kloofendal_overcast_puresky_1k"
        case .sunset: "venice_sunset_1k"
        }
    }

    /// Degrees the panorama is turned, so its main light falls well on the opening view.
    package var rotation: Float {
        switch self {
        case .studio: 300
        case .window: 240
        case .overcast: 0
        case .sunset: 200
        }
    }

    /// How much stronger its bright part (sun, softboxes) is made: a 1k panorama's sun is
    /// blurred and clipped, far weaker than the real one.
    package var lightGain: Float {
        switch self {
        case .sunset: 20
        default: 1
        }
    }

    /// Degrees the panorama is raised, for skies whose sun sits right on the horizon.
    package var lift: Float {
        switch self {
        case .sunset: 12
        default: 0
        }
    }

    package var brightness: Float {
        switch self {
        case .studio: 1
        case .window: 1.3
        case .overcast: 0.9
        case .sunset: 1.0
        }
    }


    /// Brightness above which a panorama pixel counts as a light, aimed at directly.
    package static let lightThreshold: Float = 1.5
}

// MARK: Scene description

/// What the model is made of, for every look.
package struct STLMaterial: Equatable {
    package enum Kind: Int { case opaque = 0, glass = 1, resin = 2 }
    package var albedo: SIMD3<Float>
    package var roughness: Float
    package var metalness: Float
    package var kind = Kind.opaque
    package init(albedo: SIMD3<Float>, roughness: Float, metalness: Float, kind: Kind = .opaque) {
        self.albedo = albedo; self.roughness = roughness; self.metalness = metalness; self.kind = kind
    }
}
