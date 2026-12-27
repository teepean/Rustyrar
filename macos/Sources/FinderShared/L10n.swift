import Foundation

/// The text for `key` in the user's language. The key is the English text, so it is what shows
/// when there is no translation.
///
/// The strings are in the main bundle: the app's in the app, the extension's in the extension.
public func L(_ key: String, bundle: Bundle = .main) -> String {
    bundle.localizedString(forKey: key, value: key, table: nil)
}
