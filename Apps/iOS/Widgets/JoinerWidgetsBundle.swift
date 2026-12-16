import SwiftUI
import WidgetKit

@main
struct JoinerWidgetsBundle: WidgetBundle {
    var body: some Widget {
        NeedsYouWidget()
        RunningWidget()
        MacStatusWidget()
        RunningLiveActivity()
    }
}
