import Foundation
import os.log
import SwiftUI

struct AppListView: View {
    let device: Device?
    let apps: [AppLink]
    let onClick: ((AppLink) -> Void)?

    init(device: Device, apps: [AppLink], onClick: ((AppLink) -> Void)? = nil) {
        self.device = device
        self.apps = apps
        self.onClick = onClick
    }

    @State var appClicks: [String: Int] = [:]
    @State private var errorMessage: String?
    func appPressCount(_ app: String) -> Int {
        appClicks[app] ?? 0
    }

    func incrementAppPressCount(_ app: String) {
        appClicks[app] = (appClicks[app] ?? 0) + 1
    }

    var body: some View {
        List {
            ForEach(apps) { app in
                Button(action: {
                    incrementAppPressCount(app.id)
                    Task {
                        onClick?(app)
                        do {
                            try await launchApp(app: app, device: device)
                        } catch {
                            Log.connection.error("Error opening app \(app.id, privacy: .public): \(error, privacy: .public)")
                            if let message = userVisibleRemoteErrorMessage(error) {
                                errorMessage = message
                            }
                        }
                    }
                }, label: {
                    Label {
                        Text(app.name)
                    } icon: {
                        FallibleImage(from: app.iconURL, fallback: "questionmark.app.fill", maxSize: 32)
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                            .frame(width: 32, height: 32)
                            .shadow(radius: 4)
                    }
                    .labelStyle(AppIconLabelStyle())
                })
                .sensoryFeedback(.impact, trigger: appPressCount(app.id))
            }
            if apps.isEmpty {
                Text("No apps", comment: "Text indicator that there are no apps available")
                    .foregroundStyle(.secondary)
            }
        }
        .alert(
            Text("Couldn't control the TV", comment: "Title of the watch alert when a remote command could not be delivered"),
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }),
            actions: {},
            message: { Text(errorMessage ?? "") }
        )
    }
}

struct AppIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 8) {
            configuration.icon
            configuration.title
        }
    }
}
