import SwiftUI

struct AdminView: View {
    @State private var selectedTab = 0
    @State private var joinRequests: [APIClient.JoinRequest] = []
    @State private var members: [APIClient.UserResponse] = []
    @State private var reports: [APIClient.AdminReport] = []
    @State private var myClubs: [Club] = []
    @State private var selectedClubId: UUID? = nil
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showDeleteClubConfirm = false
    @State private var showFeedback = false

    private var myId: UUID? { TokenStore.shared.userId }
    private var isGlobalAdmin: Bool { TokenStore.shared.isAdmin }

    // Falls back to TokenStore before clubs load to avoid picker flicker on first render
    private var isAnyClubAdmin: Bool {
        myClubs.isEmpty ? TokenStore.shared.isClubAdmin : myClubs.contains { $0.isClubAdmin }
    }
    private var showAdminTabs: Bool { isGlobalAdmin || isAnyClubAdmin }

    private var isClubAdminOfSelected: Bool {
        guard let id = selectedClubId else { return false }
        return myClubs.first { $0.id == id }?.isClubAdmin ?? false
    }

    private var navigationTitle: String {
        isGlobalAdmin ? "Admin" : isAnyClubAdmin ? "Club Admin" : "Members"
    }

    var body: some View {
        let _ = Redraws.note("AdminView")
        NavigationStack {
            // Watchdog crashes #175–#177 were UIKit layout loops (safe-area insets ↔ large-title
            // navigation bar ↔ scroll view) while the app was backgrounding. This screen was the
            // odd one out: a large title over a VStack whose List sat BELOW a segmented Picker
            // (and, on Members, a club Picker + Divider), so the bar couldn't treat the list as
            // its scroll view. Every tab is now a List that is the direct content under the bar,
            // with the segmented control as its first row — the same arrangement as Profile's
            // Form (avatar row inside it), so the large title matches Library and Profile.
            Group {
                if showAdminTabs && selectedTab == 1 {
                    requestsView
                } else if !showAdminTabs || selectedTab == 0 {
                    membersView
                } else {
                    reportsView
                }
            }
            .navigationTitle(navigationTitle)
            .onChange(of: selectedTab) { tab in
                Breadcrumbs.record("admin \(["members", "requests", "reports"][min(max(tab, 0), 2)])")
            }
            .alert("Error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .toolbar {
                if showAdminTabs {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button { showFeedback = true } label: {
                            Image(systemName: "exclamationmark.bubble")
                        }
                        .accessibilityLabel("Feedback")
                    }
                }
                if isGlobalAdmin && selectedTab == 0, let clubId = selectedClubId,
                   let club = myClubs.first(where: { $0.id == clubId }) {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button(role: .destructive) {
                            showDeleteClubConfirm = true
                        } label: {
                            Image(systemName: "trash")
                        }
                        .confirmationDialog(
                            "Delete \"\(club.name)\"?",
                            isPresented: $showDeleteClubConfirm,
                            titleVisibility: .visible
                        ) {
                            Button("Delete Club", role: .destructive) {
                                Task { await deleteClub(clubId) }
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This permanently deletes the club, all its books, and all messages. This cannot be undone.")
                        }
                    }
                }
            }
            .task { await load() }
            .refreshable { await load() }
            .sheet(isPresented: $showFeedback) { FeedbackView() }
        }
    }

    // MARK: - Shared rows

    // First row of every tab's List (see the note in `body`). Drawn on the list background with
    // no separator, so it reads as a control under the title rather than as a list item.
    @ViewBuilder
    private var sectionPickerRow: some View {
        if showAdminTabs {
            Picker("Section", selection: $selectedTab) {
                Text("Members").tag(0)
                Text("Requests").tag(1)
                if isGlobalAdmin {
                    Text("Reports").tag(2)
                }
            }
            .pickerStyle(.segmented)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
    }

    private var loadingRow: some View {
        ProgressView()
            .frame(maxWidth: .infinity)
            .padding(.vertical, 48)
            .listRowSeparator(.hidden)
    }

    private func emptyRow(_ symbol: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 40))
                .foregroundColor(.secondary)
            Text(text)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .listRowSeparator(.hidden)
    }

    // MARK: - Requests

    private var requestsView: some View {
        List {
            sectionPickerRow
            if isLoading && joinRequests.isEmpty {
                loadingRow
            } else if joinRequests.isEmpty {
                emptyRow("checkmark.seal", "No pending requests")
            } else {
                ForEach(joinRequests) { request in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(request.displayName).font(.headline)
                            Text(request.clubName)
                                .font(.subheadline)
                                .foregroundColor(.accentColor)
                            if let email = request.email {
                                Text(email).font(.caption).foregroundColor(.secondary)
                            }
                            Text(request.createdAt, style: .relative)
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        Spacer()
                        VStack(spacing: 6) {
                            Button("Approve") {
                                Task { await approveRequest(request.id) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .accessibilityIdentifier("approveJoinRequestButton")
                            Button("Decline") {
                                Task { await declineRequest(request.id) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(.red)
                            .accessibilityIdentifier("declineJoinRequestButton")
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.plain)
    }

    // MARK: - Members

    private var membersView: some View {
        List {
            sectionPickerRow
            if isGlobalAdmin || myClubs.count > 1 {
                Section {
                    Picker("Club", selection: $selectedClubId) {
                        if isGlobalAdmin {
                            Text("All Clubs").tag(UUID?.none)
                        }
                        ForEach(myClubs) { club in
                            Text(club.name).tag(UUID?.some(club.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .onChange(of: selectedClubId) { _ in
                        Task { await loadMembers() }
                    }
                }
            }
            Section {
                if isLoading && members.isEmpty {
                    ProgressView().frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                } else if members.isEmpty {
                    Text("No members yet.")
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                } else {
                    ForEach(members, id: \.id) { member in
                        NavigationLink(destination: MemberProfileView(member: member)) {
                            MemberRow(member: member)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if member.id != myId {
                                if let clubId = selectedClubId,
                                   isGlobalAdmin || isClubAdminOfSelected {
                                    Button {
                                        Task { await removeMember(member.id, from: clubId) }
                                    } label: {
                                        Label("Kick", systemImage: "person.badge.minus")
                                    }
                                    .tint(.orange)
                                    .accessibilityIdentifier("kickMemberButton")
                                }
                                if isGlobalAdmin {
                                    if let clubId = selectedClubId {
                                        Button {
                                            Task { await setClubAdmin(member.id, clubId: clubId, isClubAdmin: !member.isClubAdmin) }
                                        } label: {
                                            Label(
                                                member.isClubAdmin ? "Revoke Club Admin" : "Make Club Admin",
                                                systemImage: member.isClubAdmin ? "person.fill.badge.minus" : "person.fill.badge.plus"
                                            )
                                        }
                                        .tint(member.isClubAdmin ? .indigo : .teal)
                                        .accessibilityIdentifier("toggleClubAdminButton")
                                    }
                                    Button {
                                        Task { await setRole(member.id, isAdmin: !member.isAdmin) }
                                    } label: {
                                        Label(
                                            member.isAdmin ? "Demote" : "Make Admin",
                                            systemImage: member.isAdmin ? "key.slash" : "person.badge.key.fill"
                                        )
                                    }
                                    .tint(member.isAdmin ? .indigo : .blue)
                                    .accessibilityIdentifier("toggleAdminButton")
                                    Button(role: .destructive) {
                                        Task { await deleteUser(member.id) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                    .accessibilityIdentifier("deleteMemberButton")
                                }
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
    }

    // MARK: - Reports

    private var reportsView: some View {
        List {
            sectionPickerRow
            if isLoading && reports.isEmpty {
                loadingRow
            } else if reports.isEmpty {
                emptyRow("flag.slash", "No reports")
            } else {
                ForEach(reports) { report in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(report.senderName).font(.headline)
                            Spacer()
                            Text(report.reportedAt, style: .relative)
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        if let body = report.messageBody {
                            Text(body)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .lineLimit(3)
                        } else {
                            Text("[\(report.messageType.rawValue.lowercased()) message]")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .italic()
                        }
                        Text("Reported by \(report.reporterName)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            Task { await deleteReportedMessage(report) }
                        } label: {
                            Label("Delete Msg", systemImage: "trash")
                        }
                        Button {
                            Task { await dismissReport(report) }
                        } label: {
                            Label("Dismiss", systemImage: "checkmark")
                        }
                        .tint(.green)
                    }
                }
            }
        }
        .listStyle(.plain)
    }

    // MARK: - Data

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let isAdmin = TokenStore.shared.isAdmin

            // Fetch clubs first so we know actual admin status before deciding what else to fetch
            myClubs = try await APIClient.shared.getMyClubs()

            let actualIsClubAdmin = myClubs.contains { $0.isClubAdmin }
            if TokenStore.shared.isClubAdmin != actualIsClubAdmin {
                TokenStore.shared.isClubAdmin = actualIsClubAdmin
            }

            if selectedClubId == nil {
                selectedClubId = myClubs.first?.id
            }

            async let membersFetch = APIClient.shared.getMembers(clubId: selectedClubId)
            if isAdmin {
                async let requestsFetch = APIClient.shared.getJoinRequests()
                async let reportsFetch = APIClient.shared.getReports()
                (joinRequests, members, reports) = try await (requestsFetch, membersFetch, reportsFetch)
            } else if actualIsClubAdmin {
                async let requestsFetch = APIClient.shared.getJoinRequests()
                (joinRequests, members) = try await (requestsFetch, membersFetch)
            } else {
                members = try await membersFetch
                joinRequests = []
            }
        } catch {
            if !isCancellation(error) { errorMessage = "Failed to load." }
        }
    }

    private func loadMembers() async {
        do {
            members = try await APIClient.shared.getMembers(clubId: selectedClubId)
        } catch {
            if !isCancellation(error) { errorMessage = "Failed to load members." }
        }
    }

    // MARK: - Actions

    private func approveRequest(_ id: UUID) async {
        do {
            try await APIClient.shared.approveJoinRequest(id: id)
            joinRequests.removeAll { $0.id == id }
            // The approved person is now a member, but `members` is the list fetched when the tab
            // loaded — without this they only appeared after a pull-to-refresh or relaunch.
            await loadMembers()
        } catch {
            errorMessage = "Failed to approve request."
        }
    }

    private func declineRequest(_ id: UUID) async {
        do {
            try await APIClient.shared.declineJoinRequest(id: id)
            joinRequests.removeAll { $0.id == id }
        } catch {
            errorMessage = "Failed to decline request."
        }
    }

    private func removeMember(_ userId: UUID, from clubId: UUID) async {
        do {
            try await APIClient.shared.removeMember(userId: userId, clubId: clubId)
            members.removeAll { $0.id == userId }
        } catch {
            errorMessage = "Failed to remove member."
        }
    }

    private func deleteUser(_ id: UUID) async {
        do {
            try await APIClient.shared.deleteUser(id: id)
            members.removeAll { $0.id == id }
        } catch {
            errorMessage = "Failed to delete user."
        }
    }

    private func deleteReportedMessage(_ report: APIClient.AdminReport) async {
        reports.removeAll { $0.id == report.id }
        do {
            try await APIClient.shared.deleteMessage(id: report.messageId)
        } catch {
            reports.append(report)
            errorMessage = "Failed to delete message."
        }
    }

    private func dismissReport(_ report: APIClient.AdminReport) async {
        reports.removeAll { $0.id == report.id }
        do {
            try await APIClient.shared.dismissReport(id: report.id)
        } catch {
            reports.append(report)
            errorMessage = "Failed to dismiss report."
        }
    }

    private func setClubAdmin(_ userId: UUID, clubId: UUID, isClubAdmin: Bool) async {
        do {
            try await APIClient.shared.setClubAdmin(userId: userId, clubId: clubId, isClubAdmin: isClubAdmin)
            if let idx = members.firstIndex(where: { $0.id == userId }) {
                let m = members[idx]
                members[idx] = APIClient.UserResponse(
                    id: m.id, displayName: m.displayName,
                    nickname: m.nickname, avatarUrl: m.avatarUrl,
                    isAdmin: m.isAdmin, isClubAdmin: isClubAdmin,
                    preferences: m.preferences)
            }
        } catch {
            errorMessage = "Failed to update club admin status."
        }
    }

    private func deleteClub(_ clubId: UUID) async {
        do {
            try await APIClient.shared.deleteClub(clubId: clubId)
            myClubs.removeAll { $0.id == clubId }
            selectedClubId = myClubs.first?.id
            members = []
        } catch {
            errorMessage = "Failed to delete club."
        }
    }

    private func setRole(_ id: UUID, isAdmin: Bool) async {
        do {
            try await APIClient.shared.setUserRole(id: id, isAdmin: isAdmin)
            if let idx = members.firstIndex(where: { $0.id == id }) {
                let m = members[idx]
                members[idx] = APIClient.UserResponse(
                    id: m.id, displayName: m.displayName,
                    nickname: m.nickname, avatarUrl: m.avatarUrl,
                    isAdmin: isAdmin, isClubAdmin: m.isClubAdmin,
                    preferences: m.preferences)
            }
            if id == myId {
                TokenStore.shared.isAdmin = isAdmin
            }
        } catch {
            errorMessage = "Failed to update role."
        }
    }
}

private func isCancellation(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let urlError = error as? URLError, urlError.code == .cancelled { return true }
    return false
}

// MARK: - Member Row

private struct MemberRow: View {
    let member: APIClient.UserResponse
    @State private var avatarImage: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            avatarView
            VStack(alignment: .leading, spacing: 2) {
                Text(member.displayName).font(.body)
                if let nickname = member.nickname, !nickname.isEmpty {
                    Text("\"\(nickname)\"")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            if member.isAdmin {
                Image(systemName: "person.badge.key.fill")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
        .task { await loadAvatar() }
    }

    @ViewBuilder
    private var avatarView: some View {
        Group {
            if let image = avatarImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Circle()
                    .fill(Color(.systemGray4))
                    .overlay(
                        Image(systemName: "person.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.white)
                    )
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(Circle())
    }

    private func loadAvatar() async {
        guard let urlStr = member.avatarUrl, let url = URL(string: urlStr) else { return }
        if let cached = await ImageCache.shared.get(url) { avatarImage = cached; return }
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let img = UIImage(data: data) else { return }
        ImageCache.shared[url] = img
        avatarImage = img
    }
}
