import SwiftUI

struct ContentView: View {
    @AppStorage("user_is_admin") private var isAdmin = false
    @AppStorage("user_is_club_admin") private var isClubAdmin = false
    @ObservedObject private var deepLink = DeepLinkCoordinator.shared
    @State private var selectedTab = 0
    @State private var profilePath = NavigationPath()

    var body: some View {
        let _ = Redraws.note("ContentView")
        TabView(selection: $selectedTab) {
            LibraryView()
                .tabItem {
                    Label("Library", systemImage: "books.vertical.fill")
                }
                .tag(0)

            ProfileView(path: $profilePath)
                .tabItem {
                    Label("Profile", systemImage: "person.crop.circle")
                }
                .tag(1)

            AdminView()
                .tabItem {
                    Label(
                        isAdmin ? "Admin" : isClubAdmin ? "Club Admin" : "Members",
                        systemImage: isAdmin ? "person.badge.key.fill" : "person.2.fill"
                    )
                }
                .tag(2)
        }
        .onChange(of: selectedTab) { tab in
            if tab == 1 { profilePath = NavigationPath() }
            let names = ["Library", "Profile", "Admin"]
            Breadcrumbs.record("tab \(names.indices.contains(tab) ? names[tab] : String(tab))")
        }
        .onChange(of: deepLink.pendingBookId) { bookId in
            if bookId != nil { selectedTab = 0 }
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(AuthViewModel())
    }
}
