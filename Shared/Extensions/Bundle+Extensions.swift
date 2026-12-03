import Foundation

extension Bundle {
    var name: String? {
        infoDictionary?["CFBundleName"] as? String
    }

    /// The name that Finder and the Dock show, such as "iMCP Next".
    var displayName: String? {
        infoDictionary?["CFBundleDisplayName"] as? String ?? name
    }

    var shortVersionString: String? {
        infoDictionary?["CFBundleShortVersionString"] as? String
    }

    var copyright: String? {
        infoDictionary?["NSHumanReadableCopyright"] as? String
    }
}
