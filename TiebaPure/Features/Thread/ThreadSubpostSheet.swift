import SwiftUI
import UIKit

struct SubpostListSheet: View {
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var contentSubmissionSettingsStore: ContentSubmissionSettingsStore
    @Environment(\.readingPreferences) private var readingPreferences
    @ObservedObject private var blocklistStore = BlocklistStore.shared

    // pb/floor carries no client page-size field; the server pages replies
    // ten at a time. A short or empty page therefore ends pagination, while
    // the snapshot subpostCount would freeze out replies posted after the
    // thread page loaded.
    private static let subpostsPageSize = 10

    let account: Account?
    let thread: ThreadSummary
    let forum: Forum
    let threadAuthorID: Int64?
    let onPostLikeChanged: (Post) -> Void
    let onInteractiveDismiss: () -> Void

    @State private var post: Post
    @State private var subposts: [Subpost] = []
    @State private var nextPage = 1
    @State private var isLoading = false
    @State private var hasMore = true
    @State private var didLoad = false
    @State private var errorMessage: String?
    @State private var requestGeneration = 0
    @State private var loadTask: Task<[Subpost], Error>?
    @State private var selectedUser: UserSummary?
    @State private var userResolutionTask: Task<Void, Never>?
    @State private var userResolutionGeneration = 0
    @State private var userResolutionError: String?
    @State private var updatingLikeIDs = Set<UInt64>()
    @State private var likeTasks: [UInt64: Task<Void, Never>] = [:]
    @State private var likeActionError: String?
    @State private var composerRoute: ContentComposerRoute?
    @State private var contentActionError: String?
    @State private var pendingSubmittedSubpostID: UInt64?
    @State private var hasPendingSubmission = false
    @State private var pendingSubmissionAccount: Account?
    @State private var pendingSubmissionRouteID: UUID?
    @State private var submissionReloadGeneration = 0
    @State private var submissionReloadTask: Task<Void, Never>?

    init(
        account: Account?,
        thread: ThreadSummary,
        forum: Forum,
        post: Post,
        initialSubpostID: UInt64? = nil,
        threadAuthorID: Int64?,
        onPostLikeChanged: @escaping (Post) -> Void,
        onInteractiveDismiss: @escaping () -> Void
    ) {
        self.account = account
        self.thread = thread
        self.forum = forum
        self.threadAuthorID = threadAuthorID
        self.onPostLikeChanged = onPostLikeChanged
        self.onInteractiveDismiss = onInteractiveDismiss
        _post = State(initialValue: post)
        _pendingSubmittedSubpostID = State(initialValue: initialSubpostID)
    }

    var body: some View {
        SubpostSheetInteractiveDismissSurface(
            isEnabled: selectedUser == nil,
            onDismiss: onInteractiveDismiss
        ) {
            NavigationStack {
                Group {
                if isLoading && didLoad == false {
                    ReaderStateView.loading("加载回复")
                } else if let errorMessage, subposts.isEmpty {
                    ReaderStateScrollView(refresh: { await reload() }) {
                        ReaderStateView.error(message: errorMessage) {
                            Task { await reload() }
                        }
                    }
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            GeometryReader { proxy in
                                Color.clear.preference(
                                    key: SubpostSheetScrollTopPreferenceKey.self,
                                    value: Optional(proxy.frame(
                                        in: .named(SubpostSheetScrollCoordinateSpace.name)
                                    ).minY)
                                )
                            }
                            .frame(height: 0)
                            .accessibilityHidden(true)

                            ReaderCard(
                                showsDivider: false,
                                contentBottomPadding: ThreadPostMetadataPlacement.standaloneReply.cardBottomPadding
                            ) {
                                VStack(alignment: .leading, spacing: ThreadReplyLayout.headerContentSpacing) {
                                    UserHeaderView(
                                        author: post.author,
                                        floor: post.floor,
                                        isThreadAuthor: post.author.id == threadAuthorID,
                                        trailingLikeCount: post.likeCount,
                                        isLiked: post.isLiked,
                                        isLikeUpdating: updatingLikeIDs.contains(post.id),
                                        onToggleLike: contentSubmissionSettingsStore.likesEnabled
                                            ? { togglePostLike() }
                                            : nil,
                                        likeAccessibilityIdentifier: "thread-subpost-parent-like-button",
                                        onOpenUser: { openUser(post.author) }
                                    )

                                    VStack(alignment: .leading, spacing: ThreadReplyLayout.bodyStackSpacing) {
                                        ContentBlocksView(
                                            blocks: post.blocks,
                                            textStyle: .reply,
                                            lineLimit: ThreadContentDisplayPolicy.detailLineLimit,
                                            readerFontSize: readingPreferences.fontSize,
                                            readerFontFamily: readingPreferences.fontFamily,
                                            readerLineSpacing: readingPreferences.lineSpacing,
                                            inlineAccessibilityIdentifier: "thread-subpost-parent-text",
                                            onPlainTextTap: contentSubmissionSettingsStore.repliesEnabled
                                                ? openParentReplyComposer
                                                : nil
                                        )
                                        ThreadPostMetadataView(
                                            createdAt: post.createdAt,
                                            ipAddress: ThreadPostMetadataText.firstLocation(
                                                post.ipAddress,
                                                post.author.ipAddress
                                            ),
                                            accessibilityIdentifier: "thread-subpost-parent-metadata",
                                            replyAccessibilityLabel: "回复第\(post.floor)楼",
                                            replyAccessibilityIdentifier: "subposts-compose-reply-button",
                                            onReply: contentSubmissionSettingsStore.repliesEnabled
                                                ? openParentReplyComposer
                                                : nil
                                        )
                                    }
                                    .padding(.leading, ThreadReplyLayout.bodyLeadingInset)
                                }
                            }

                            SubpostSectionSeparator()

                            ForEach(Array(subposts.enumerated()), id: \.element.id) { index, subpost in
                                SubpostRowView(
                                    subpost: subpost,
                                    threadAuthorID: threadAuthorID,
                                    onOpenUser: openUser,
                                    isLikeUpdating: updatingLikeIDs.contains(subpost.id),
                                    onToggleLike: contentSubmissionSettingsStore.likesEnabled
                                        ? { toggleSubpostLike(subpost) }
                                        : nil,
                                    onReply: contentSubmissionSettingsStore.repliesEnabled
                                        ? { openSubpostReplyComposer(subpost) }
                                        : nil
                                )
                                    .onAppear {
                                        guard PaginationPrefetchPolicy.shouldLoadMore(
                                            currentIndex: index,
                                            totalCount: subposts.count
                                        ) else { return }
                                        Task { await loadMore() }
                                    }
                            }

                            if isLoading, didLoad {
                                ProgressView()
                                    .padding(TiebaPureTheme.Spacing.md)
                            }

                            if let errorMessage {
                                InlineLoadErrorView(message: errorMessage) {
                                    Task {
                                        if nextPage <= 1 { await reload() } else { await loadMore() }
                                    }
                                }
                            } else if hasMore, isLoading == false, didLoad {
                                Button {
                                    Task { await loadMore() }
                                } label: {
                                    Text("加载更多楼中楼回复")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.plain)
                                .minTouchTarget()
                                .padding(.vertical, TiebaPureTheme.Spacing.xs)
                                .accessibilityIdentifier("subposts-load-more")
                            }

                            Color.clear
                                .frame(height: 24)
                                .accessibilityHidden(true)
                        }
                        .readableWidth()
                    }
                    .coordinateSpace(name: SubpostSheetScrollCoordinateSpace.name)
                    .subpostSheetLegacyScrollTelemetry()
                    .background(TiebaPureTheme.ColorToken.readerGroupedBackground)
                }
                }
                .navigationTitle(SubpostSheetTitle.text(
                    floor: post.floor,
                    count: max(post.subpostCount, subposts.count)
                ))
                .navigationBarTitleDisplayMode(.inline)
                // User profiles pushed inside this sheet need a stable image
                // of the sheet root for the middle-screen interactive return.
                .interactiveNavigationPopRevealSource()
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        SubpostSheetDismissButton()
                    }
                }
                .navigationDestination(isPresented: selectedUserIsActive) {
                    if let selectedUser {
                        UserProfileView(
                            account: account,
                            user: selectedUser,
                            sourceThreadID: threadID,
                            onReturnToSourceThread: {
                                self.selectedUser = nil
                            }
                        )
                        .interactiveNavigationPopStateSync {
                            self.selectedUser = nil
                        }
                    }
                }
                .alert("提示", isPresented: likeActionErrorIsPresented) {
                    Button("好", role: .cancel) {
                        likeActionError = nil
                    }
                } message: {
                    Text(likeActionError ?? "")
                }
                .alert("无法打开用户主页", isPresented: userResolutionErrorIsPresented) {
                    Button("好", role: .cancel) {
                        userResolutionError = nil
                    }
                } message: {
                    Text(userResolutionError ?? "")
                }
                .alert("提示", isPresented: contentActionErrorIsPresented) {
                    Button("好", role: .cancel) {
                        contentActionError = nil
                    }
                } message: {
                    Text(contentActionError ?? "")
                }
                .sheet(item: $composerRoute, onDismiss: handleComposerDismissed) { route in
                    if let account {
                        let presentationGeneration = submissionReloadGeneration
                        ContentComposerPresentation(
                            account: account,
                            target: route.target,
                            onDismiss: { composerRoute = nil },
                            onSent: { receipt in
                                guard self.account?.sessionIdentity == account.sessionIdentity,
                                      composerRoute?.id == route.id,
                                      presentationGeneration == submissionReloadGeneration else { return }
                                pendingSubmittedSubpostID = receipt.postID
                                hasPendingSubmission = true
                                pendingSubmissionAccount = account
                                pendingSubmissionRouteID = route.id
                            },
                            onDraftCleanupFailure: {
                                contentActionError = "内容已发送，但本机草稿未能清除。重新打开编辑器前请先重试草稿读取。"
                            }
                        )
                        .environmentObject(environment)
                    }
                }
            }
            .task {
                guard didLoad == false else { return }
                await reload()
            }
            .onChange(of: blocklistStore.entries) { _ in
                subposts.removeAll { TiebaContentFilter.shouldKeep(subpost: $0) == false }
            }
            .onDisappear {
                cancelSubmissionReload()
                loadTask?.cancel()
                requestGeneration += 1
                isLoading = false
                cancelLikeTasks()
                cancelUserResolution()
                hasPendingSubmission = false
                pendingSubmissionAccount = nil
                pendingSubmissionRouteID = nil
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemBackground))
        }
    }

    private var selectedUserIsActive: Binding<Bool> {
        Binding(
            get: { selectedUser != nil },
            set: { isActive in
                if isActive == false { selectedUser = nil }
            }
        )
    }

    private var likeActionErrorIsPresented: Binding<Bool> {
        Binding(
            get: { likeActionError != nil },
            set: { isPresented in
                if isPresented == false { likeActionError = nil }
            }
        )
    }

    private var userResolutionErrorIsPresented: Binding<Bool> {
        Binding(
            get: { userResolutionError != nil },
            set: { isPresented in
                if isPresented == false { userResolutionError = nil }
            }
        )
    }

    private var contentActionErrorIsPresented: Binding<Bool> {
        Binding(
            get: { contentActionError != nil },
            set: { isPresented in
                if isPresented == false { contentActionError = nil }
            }
        )
    }

    private var threadID: Int64 { thread.id }
    private var forumID: Int64 { forum.id }

    private func handleComposerDismissed() {
        guard hasPendingSubmission,
              let submittedAccount = pendingSubmissionAccount,
              pendingSubmissionRouteID != nil else { return }
        hasPendingSubmission = false
        pendingSubmissionAccount = nil
        pendingSubmissionRouteID = nil
        guard account?.sessionIdentity == submittedAccount.sessionIdentity else { return }

        submissionReloadTask?.cancel()
        submissionReloadGeneration += 1
        let generation = submissionReloadGeneration
        submissionReloadTask = Task { @MainActor in
            guard composerRoute == nil else { return }
            await reload()
            guard Task.isCancelled == false,
                  generation == submissionReloadGeneration,
                  account?.sessionIdentity == submittedAccount.sessionIdentity,
                  composerRoute == nil else { return }
            submissionReloadTask = nil
        }
    }

    private func openParentReplyComposer() {
        guard contentSubmissionSettingsStore.repliesEnabled else {
            contentActionError = "请先在设置中开启“允许回帖”。"
            return
        }
        guard account != nil else {
            contentActionError = "登录后才能回复楼层。"
            return
        }
        cancelSubmissionReload()
        composerRoute = ContentComposerRoute(
            target: .postReply(thread: thread, forum: forum, post: post)
        )
    }

    private func openSubpostReplyComposer(_ subpost: Subpost) {
        guard contentSubmissionSettingsStore.repliesEnabled else {
            contentActionError = "请先在设置中开启“允许回帖”。"
            return
        }
        guard account != nil else {
            contentActionError = "登录后才能回复用户。"
            return
        }
        cancelSubmissionReload()
        composerRoute = ContentComposerRoute(
            target: .subpostReply(
                thread: thread,
                forum: forum,
                parentPost: post,
                subpost: subpost
            )
        )
    }

    private func openUser(_ user: UserSummary) {
        cancelUserResolution()
        userResolutionError = nil
        guard user.id <= 0 else {
            selectedUser = user
            return
        }

        let name = TiebaUserName.referenceText(user.displayNameResolved)
        userResolutionGeneration += 1
        let generation = userResolutionGeneration
        userResolutionTask = Task {
            do {
                let resolved = try await environment.api.resolveUser(named: name)
                try Task.checkCancellation()
                guard generation == userResolutionGeneration else { return }
                userResolutionTask = nil
                selectedUser = resolved
            } catch {
                guard generation == userResolutionGeneration else { return }
                userResolutionTask = nil
                guard Task.isCancelled == false,
                      (error is CancellationError) == false,
                      (error as? URLError)?.code != .cancelled else {
                    return
                }
                userResolutionError = ReaderErrorMessage.message(for: error)
            }
        }
    }

    private func cancelUserResolution() {
        userResolutionTask?.cancel()
        userResolutionTask = nil
        userResolutionGeneration += 1
    }

    private func cancelSubmissionReload() {
        submissionReloadTask?.cancel()
        submissionReloadTask = nil
        submissionReloadGeneration += 1
    }

    private func reload() async {
        loadTask?.cancel()
        requestGeneration += 1
        isLoading = false
        nextPage = 1
        hasMore = true
        errorMessage = nil
        if subposts.isEmpty {
            didLoad = false
        }
        await loadMore(generation: requestGeneration)
    }

    private func loadMore() async {
        await loadMore(generation: requestGeneration)
    }

    private func loadMore(
        generation: Int,
        consecutiveHiddenPageCount: Int = 0
    ) async {
        guard isLoading == false, hasMore else { return }
        isLoading = true
        errorMessage = nil
        var continuation: LocallyFilteredPaginationDecision?

        do {
            let requestedPage = nextPage
            let requestedSubpostID = requestedPage == 1
                ? (pendingSubmittedSubpostID ?? 0)
                : 0
            let task = Task { try await environment.api.subposts(
                account: account,
                threadID: threadID,
                postID: post.id,
                forumID: forumID,
                page: requestedPage,
                subpostID: requestedSubpostID
            ) }
            loadTask = task
            let loaded = try await task.value
            guard generation == requestGeneration else { return }
            let visibleSubposts = loaded.filter(TiebaContentFilter.shouldKeep(subpost:))
            if requestedPage == 1 {
                subposts = visibleSubposts
                pendingSubmittedSubpostID = nil
            } else {
                let knownIDs = Set(subposts.map(\.id))
                subposts.append(contentsOf: visibleSubposts.filter { knownIDs.contains($0.id) == false })
            }
            // The API deliberately returns an unfiltered page so local
            // blocking cannot shorten the apparent server page.
            hasMore = loaded.count == Self.subpostsPageSize
            nextPage = requestedPage + 1
            continuation = LocallyFilteredPaginationPolicy.decision(
                visibleItemCount: visibleSubposts.count,
                serverHasMore: hasMore,
                consecutiveHiddenPageCount: consecutiveHiddenPageCount
            )
        } catch is CancellationError {
            guard generation == requestGeneration else { return }
            loadTask = nil
            isLoading = false
            return
        } catch {
            guard generation == requestGeneration else { return }
            errorMessage = ReaderErrorMessage.message(for: error)
        }
        guard generation == requestGeneration else { return }
        loadTask = nil
        isLoading = false
        didLoad = true
        if let continuation, continuation.shouldAutomaticallyLoadNextPage {
            await loadMore(
                generation: generation,
                consecutiveHiddenPageCount: continuation.consecutiveHiddenPageCount
            )
        }
    }

    private func togglePostLike() {
        guard contentSubmissionSettingsStore.likesEnabled else { return }
        let objectType: TiebaLikeObjectType = post.floor == 1 ? .thread : .post
        performLikeMutation(
            id: post.id,
            objectType: objectType,
            currentlyLiked: post.isLiked
        ) { liked in
            guard post.isLiked != liked else { return }
            post.isLiked = liked
            post.likeCount = max(post.likeCount + (liked ? 1 : -1), 0)
            onPostLikeChanged(post)
        }
    }

    private func toggleSubpostLike(_ subpost: Subpost) {
        guard contentSubmissionSettingsStore.likesEnabled else { return }
        performLikeMutation(
            id: subpost.id,
            objectType: .subpost,
            currentlyLiked: subpost.isLiked
        ) { liked in
            guard let index = subposts.firstIndex(where: { $0.id == subpost.id }),
                  subposts[index].isLiked != liked else { return }
            subposts[index].isLiked = liked
            subposts[index].likeCount = max(subposts[index].likeCount + (liked ? 1 : -1), 0)
        }
    }

    private func performLikeMutation(
        id: UInt64,
        objectType: TiebaLikeObjectType,
        currentlyLiked: Bool,
        apply: @escaping (Bool) -> Void
    ) {
        guard contentSubmissionSettingsStore.likesEnabled else { return }
        guard updatingLikeIDs.contains(id) == false else { return }
        guard let account else {
            likeActionError = "登录后才能点赞。"
            return
        }

        let targetState = currentlyLiked == false
        updatingLikeIDs.insert(id)
        likeActionError = nil
        let task = Task {
            do {
                try await environment.socialMutationCoordinator.setPostLiked(
                    account: account,
                    threadID: threadID,
                    postID: id,
                    objectType: objectType,
                    liked: targetState
                )
                try Task.checkCancellation()
                apply(targetState)
            } catch is CancellationError {
                // The coordinator keeps an already-started write alive; this
                // sheet only stops applying the result to stale view state.
            } catch {
                likeActionError = ReaderErrorMessage.message(for: error)
            }
            updatingLikeIDs.remove(id)
            likeTasks[id] = nil
        }
        likeTasks[id] = task
    }

    private func cancelLikeTasks() {
        likeTasks.values.forEach { $0.cancel() }
        likeTasks.removeAll()
        updatingLikeIDs.removeAll()
    }
}

enum SubpostDetailSectionLayout {
    static let separatorHeight: CGFloat = TiebaPureTheme.Spacing.sm
}

private struct SubpostSectionSeparator: View {
    var body: some View {
        ZStack {
            TiebaPureTheme.ColorToken.readerSectionBand

            VStack(spacing: 0) {
                Divider()
                Spacer(minLength: 0)
                Divider()
            }
        }
        .frame(height: SubpostDetailSectionLayout.separatorHeight)
        .accessibilityHidden(true)
    }
}

private struct SubpostRowView: View {
    @Environment(\.readingPreferences) private var readingPreferences

    let subpost: Subpost
    let threadAuthorID: Int64?
    let onOpenUser: ((UserSummary) -> Void)?
    let isLikeUpdating: Bool
    let onToggleLike: (() -> Void)?
    let onReply: (() -> Void)?

    var body: some View {
        ReaderCard(
            contentBottomPadding: ThreadPostMetadataPlacement.standaloneReply.cardBottomPadding
        ) {
            VStack(alignment: .leading, spacing: ThreadReplyLayout.headerContentSpacing) {
                UserHeaderView(
                    author: subpost.author,
                    floor: subpost.floor,
                    isThreadAuthor: isThreadAuthor,
                    nameTone: .secondary,
                    showsFloorBadge: true,
                    trailingLikeCount: subpost.likeCount,
                    isLiked: subpost.isLiked,
                    isLikeUpdating: isLikeUpdating,
                    onToggleLike: onToggleLike,
                    likeAccessibilityIdentifier: "thread-subpost-like-button-\(subpost.id)",
                    onOpenUser: onOpenUser.map { open in { open(subpost.author) } }
                )

                VStack(alignment: .leading, spacing: ThreadReplyLayout.bodyStackSpacing) {
                    ContentBlocksView(
                        blocks: subpost.blocks,
                        textStyle: .reply,
                        lineLimit: ThreadContentDisplayPolicy.detailLineLimit,
                        readerFontSize: readingPreferences.fontSize,
                        readerFontFamily: readingPreferences.fontFamily,
                        readerLineSpacing: readingPreferences.lineSpacing,
                        inlineAccessibilityIdentifier: "thread-subpost-text",
                        onOpenUser: onOpenUser,
                        onPlainTextTap: onReply
                    )
                    ThreadPostMetadataView(
                        createdAt: subpost.createdAt,
                        ipAddress: ThreadPostMetadataText.firstLocation(
                            subpost.ipAddress,
                            subpost.author.ipAddress
                        ),
                        accessibilityIdentifier: "thread-subpost-metadata",
                        replyAccessibilityLabel: "回复用户\(subpost.author.displayNameResolved)",
                        replyAccessibilityIdentifier: "subpost-reply-button-\(subpost.id)",
                        onReply: onReply
                    )
                }
                .padding(.leading, ThreadReplyLayout.bodyLeadingInset)
            }
        }
    }

    private var isThreadAuthor: Bool {
        guard let threadAuthorID else { return false }
        return threadAuthorID != 0 && subpost.author.id == threadAuthorID
    }
}

enum SubpostSheetTitle {
    static func text(floor: Int, count: Int) -> String {
        let floorText = floor > 0 ? "\(floor)楼" : "本楼"
        return "\(floorText)的回复(\(max(count, 0))条)"
    }
}

extension View {
    func subpostInteractivePresentation() -> some View {
        presentationDetents([.large])
            .presentationDragIndicator(.hidden)
            .presentationBackground(.clear)
            .interactiveDismissDisabled()
    }
}
