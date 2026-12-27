import FinderShared
import RustyRARKit
import SwiftUI

struct GeneralPane: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        SettingsPane {
            SectionTitle(text: L("New Archives"))
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 12) {
                FormRow(label: L("Format")) {
                    Picker(L("Format"), selection: $model.general.format) {
                        ForEach(model.formats, id: \.self) { Text(verbatim: $0.label).tag($0) }
                    }
                    .labelsHidden().fixedSize().accessibilityLabel(L("Format of new archives"))
                }
                FormRow(label: L("Level")) {
                    if model.levels.isEmpty {
                        Text(L("A TAR is not compressed.")).foregroundColor(.secondary)
                    } else {
                        // Side by side as in the sheet, if the words are short enough.
                        ViewThatFits(in: .horizontal) {
                            levels.pickerStyle(.segmented).fixedSize()
                            levels.pickerStyle(.menu).fixedSize()
                        }
                    }
                }
            }
            Caption(text: L("\"Add to Archive…\" starts with these. The items in Finder that name a 7Z or ZIP file always use the Normal level."), lines: nil)
            Divider()
            SectionTitle(text: L("After Extracting"))
            Picker(L("After Extracting"), selection: $model.general.afterExtracting) {
                Text(L("Do Nothing")).tag(AfterExtracting.nothing)
                Text(L("Show in Finder")).tag(AfterExtracting.showInFinder)
            }
            .pickerStyle(.radioGroup).labelsHidden()
            Caption(text: L("For several archives, Finder comes to the front once, when all of them are ready. If something failed or was left out, the message about it stays in front instead."), lines: nil)
        }
    }

    private var levels: some View {
        Picker(L("Level"), selection: $model.general.level) {
            ForEach(model.levels, id: \.self) { Text($0.label).tag($0) }
        }
        .labelsHidden().accessibilityLabel(L("Level of new archives"))
    }
}
