import Testing
@testable import DynamicLinks

/// GRIVN-496: the deferred lookup sends the device's first language, the one
/// the browser sent with the click, whatever languages the app comes in.
@Suite struct DeviceLanguageTests {

    @Test(arguments: [
        (["es-ES", "en-US"], "es"),
        (["zh-Hans-CN", "en-CN"], "zh"),
        (["es-419"], "es"),
        (["yue-Hant-HK", "en-HK"], "zh"),
        (["fil-PH"], "fil"),
        (["en"], "en"),
        ([], "unknown"),
        ([""], "unknown"),
    ])
    func firstLanguageWithoutRegionOrScript(preferred: [String], sent: String) {
        #expect(DeferredLinkContext.deviceLanguage(preferredLanguages: preferred) == sent)
    }
}
