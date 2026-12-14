import SwiftUI
import WidgetKit

@main
struct PrivyGalleryWidgetsBundle: WidgetBundle {
    var body: some Widget {
        StealthAlbumWidget()
        #if !targetEnvironment(macCatalyst)
        QuickEntryControlWidget()
        #endif
    }
}
