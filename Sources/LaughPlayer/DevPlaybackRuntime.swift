import Foundation

/// DevLaughPlayer (`com.laughplayer.dev`) vs shipped `com.laughplayer.app`.
enum LaughDevRuntime {
    static var isDevApp: Bool {
        Bundle.main.bundleIdentifier == "com.laughplayer.dev"
    }
}
